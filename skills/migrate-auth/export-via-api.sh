#!/bin/bash
# Supabase auth export via GoTrue Admin API — NO direct Postgres access required.
#
# Use this when you canNOT get SUPABASE_DB_URL (locked out of the source
# dashboard, or only a service key was handed to you). The service_role JWT — or
# a new-style `sb_secret_...` key — is also the GoTrue admin credential, so it can
# list every user through /auth/v1/admin/users even though PostgREST only exposes
# the public/storage schemas and never auth.*.
#
# What this CAN recover (API returns it): id (UUID), email, phone, confirmed-at
# timestamps, user_metadata, app_metadata, is_anonymous, banned_until, and the
# full identities[] array (OAuth linkages).
#
# What this CANNOT recover: encrypted_password. The Admin API deliberately never
# returns bcrypt hashes, and no service/secret key can read the auth schema over
# REST. Password continuity therefore needs the JIT bridge (jit-password-bridge.ts)
# or a forced reset — see SKILL.md "Path B, step 3". Rows are written with an empty
# password and listed in password-migration-manifest.json.
#
# Output files (same target shape as the direct-DB path, so step 2 "Apply to
# target" in SKILL.md is identical):
#   auth-import.sql                    INSERT ... ON CONFLICT into auth.users (UUIDs preserved)
#   identities-import.sql              INSERT into auth.user_providers (OAuth only)
#   password-migration-manifest.json   every user with no portable hash + their providers
#
# Usage:
#   export SUPABASE_URL='https://<ref>.supabase.co'
#   export SUPABASE_SERVICE_KEY='<service_role JWT or sb_secret_...>'
#   ./export-via-api.sh
#
# The service key is read from the environment and never echoed.

set -euo pipefail

PER_PAGE="${PER_PAGE:-1000}"
RAW="${RAW:-users-raw.json}"

# --- 1. Paginate the Admin API into one JSON array ------------------------------
# Loop until a page comes back empty. Works regardless of whether this GoTrue
# version paginates by ?page= or returns everything at once.
#
# SKIP_FETCH=1 reuses an existing $RAW (a saved Admin API dump) and jumps straight
# to the transform — handy for re-running the mapping or testing against a fixture.
if [ "${SKIP_FETCH:-}" = "1" ]; then
  [ -s "$RAW" ] || { echo "SKIP_FETCH=1 but $RAW is missing/empty" >&2; exit 1; }
  echo "SKIP_FETCH=1 — transforming existing $RAW ($(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$RAW") users)"
else
: "${SUPABASE_URL:?set SUPABASE_URL=https://<ref>.supabase.co}"
: "${SUPABASE_SERVICE_KEY:?set SUPABASE_SERVICE_KEY=<service_role or sb_secret_ key>}"

URL="${SUPABASE_URL%/}"
echo "[]" > "$RAW"
page=1
total=0
while : ; do
  body="$(curl -sS --fail-with-body \
    -H "apikey: ${SUPABASE_SERVICE_KEY}" \
    -H "Authorization: Bearer ${SUPABASE_SERVICE_KEY}" \
    "${URL}/auth/v1/admin/users?page=${page}&per_page=${PER_PAGE}")" || {
      echo "ERROR: Admin API call failed on page ${page}." >&2
      echo "  A 401 means the key is anon/publishable (not admin) — you need the" >&2
      echo "  service_role JWT or an sb_secret_ key. Publishable keys cannot list users." >&2
      exit 1
    }
  n="$(RAW_BODY="$body" python3 -c '
import json, os
d = json.loads(os.environ["RAW_BODY"])
u = d.get("users", d if isinstance(d, list) else [])
print(len(u))')"
  [ "$n" -eq 0 ] && break
  # merge this page into the accumulator
  RAW_BODY="$body" python3 - "$RAW" <<'PY'
import json, os, sys
acc_path = sys.argv[1]
page = json.loads(os.environ["RAW_BODY"])
users = page.get("users", page if isinstance(page, list) else [])
acc = json.load(open(acc_path))
acc.extend(users)
json.dump(acc, open(acc_path, "w"))
PY
  total=$((total + n))
  echo "  page ${page}: +${n} users (running total ${total})"
  [ "$n" -lt "$PER_PAGE" ] && break
  page=$((page + 1))
done
echo "Fetched ${total} users → ${RAW}"
fi

# --- 2. Transform JSON → SQL + manifest ----------------------------------------
python3 - "$RAW" <<'PY'
import json, sys

users = json.load(open(sys.argv[1]))

def q(v):
    """Postgres string literal (standard_conforming_strings=on: backslashes are literal,
    which is what we want for JSON payloads)."""
    if v is None:
        return "NULL"
    return "'" + str(v).replace("'", "''") + "'"

def qjson(v):
    if not v:
        return "'{}'::jsonb"
    return "'" + json.dumps(v).replace("'", "''") + "'::jsonb"

def ts(v):
    return q(v) if v else "now()"

auth_lines, ident_lines, manifest = [], [], []

for u in users:
    uid   = u.get("id")
    email = u.get("email")
    if not uid:
        continue
    email_verified = "true" if u.get("email_confirmed_at") else "false"
    is_anon        = "true" if u.get("is_anonymous") else "false"
    # Supabase convention: app_metadata = admin-set (→ profile), user_metadata = user-editable (→ metadata).
    metadata = u.get("user_metadata") or u.get("raw_user_meta_data") or {}
    profile  = u.get("app_metadata")  or u.get("raw_app_meta_data")  or {}

    # password '' — the API cannot supply the hash; JIT bridge or reset fills it later.
    auth_lines.append(
        "INSERT INTO auth.users "
        "(id, email, password, email_verified, created_at, updated_at, metadata, profile, is_anonymous) VALUES ("
        f"{q(uid)}, {q(email)}, '', {email_verified}, "
        f"{ts(u.get('created_at'))}, {ts(u.get('updated_at'))}, "
        f"{qjson(metadata)}, {qjson(profile)}, {is_anon}) "
        "ON CONFLICT (id) DO UPDATE SET email=EXCLUDED.email, email_verified=EXCLUDED.email_verified, "
        "metadata=EXCLUDED.metadata, profile=EXCLUDED.profile, updated_at=EXCLUDED.updated_at;"
    )

    providers = []
    for idn in (u.get("identities") or []):
        provider = idn.get("provider")
        if not provider or provider == "email":
            continue  # email identity is redundant with auth.users.password
        # provider's account id: newer GoTrue → provider_id, older → id, or sub inside identity_data
        idata = idn.get("identity_data") or {}
        acct  = idn.get("provider_id") or idn.get("id") or idata.get("sub") or idata.get("provider_id")
        providers.append(provider)
        ident_lines.append(
            "INSERT INTO auth.user_providers "
            "(id, user_id, provider, provider_account_id, provider_data, created_at, updated_at) VALUES ("
            f"gen_random_uuid(), {q(uid)}, {q(provider)}, {q(acct)}, {qjson(idata)}, "
            f"{ts(idn.get('created_at'))}, {ts(idn.get('updated_at'))}) ON CONFLICT DO NOTHING;"
        )

    # Every API-exported user has no portable password. OAuth-only users don't need
    # one; email/password users need JIT or reset. Record both so the operator can target.
    manifest.append({
        "id": uid,
        "email": email,
        "oauth_providers": providers,
        "password_only": len(providers) == 0 and not u.get("is_anonymous"),
    })

with open("auth-import.sql", "w") as f:
    f.write("-- auth.users export via GoTrue Admin API (UUIDs preserved, password empty)\n")
    f.write("\n".join(auth_lines) + "\n")

with open("identities-import.sql", "w") as f:
    f.write("-- OAuth identities → auth.user_providers (email identities filtered out)\n")
    f.write(("\n".join(ident_lines) + "\n") if ident_lines else "-- no OAuth identities\n")

with open("password-migration-manifest.json", "w") as f:
    json.dump({
        "total_users": len(manifest),
        "password_only_users": sum(1 for m in manifest if m["password_only"]),
        "oauth_users": sum(1 for m in manifest if m["oauth_providers"]),
        "users": manifest,
    }, f, indent=2)

print(f"auth-import.sql:      {len(auth_lines)} users")
print(f"identities-import.sql:{len(ident_lines)} OAuth linkages")
po = sum(1 for m in manifest if m['password_only'])
print(f"manifest: {po} email/password users need JIT-or-reset, "
      f"{sum(1 for m in manifest if m['oauth_providers'])} OAuth users re-auth via provider")
PY

echo
echo "Next:"
echo "  1. Apply auth-import.sql + identities-import.sql to the InsForge target"
echo "     (SKILL.md Path B step 2 — same 'Apply to target' as the direct-DB path)."
echo "  2. Close the password gap for the email/password users in the manifest:"
echo "     deploy jit-password-bridge.ts (seamless) OR send InsForge reset emails (simple)."
