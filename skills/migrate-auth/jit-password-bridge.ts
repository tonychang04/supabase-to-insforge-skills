// jit-password-bridge — Just-In-Time password migration (Supabase → InsForge)
//
// WHY THIS EXISTS
//   The Admin API export (export-via-api.sh) can move every user WITHOUT the
//   source DB password, but it cannot recover the bcrypt hash — GoTrue never
//   returns it. So API-migrated users land in InsForge with an empty password.
//   This edge function closes that gap lazily, the way Auth0's "trickle
//   migration" does: the FIRST time a user logs in, verify their plaintext
//   password against the STILL-RUNNING old Supabase project (anon key is enough —
//   /auth/v1/token is a public endpoint), and on success write the bcrypt hash
//   into InsForge. Every later login is fully native InsForge. Users never notice.
//
//   Keep the old Supabase project alive through the transition window. After a
//   few weeks, send InsForge reset emails to whoever in
//   password-migration-manifest.json still has an empty password, then retire it.
//
// DEPLOY (InsForge CLI)
//   npx @insforge/cli secrets add SUPABASE_URL       'https://<ref>.supabase.co'
//   npx @insforge/cli secrets add SUPABASE_ANON_KEY  '<anon or sb_publishable_ key>'
//   npx @insforge/cli secrets add INSFORGE_DB_URL    'postgresql://postgres:<pw>@<host>:5432/insforge?sslmode=require'
//   npx @insforge/cli functions deploy jit-password-bridge --file ./jit-password-bridge.ts
//
// FRONTEND WIRING
//   On the InsForge sign-in path, call this function BEFORE the normal InsForge
//   password login. If it returns { migrated: true }, retry the native login and
//   it will now succeed. Treat { ok: false } as "invalid credentials".
//
//     const r = await fetch(`${INSFORGE_URL}/functions/v1/jit-password-bridge`, {
//       method: "POST",
//       headers: { "Content-Type": "application/json" },
//       body: JSON.stringify({ email, password }),
//     }).then(r => r.json());
//     // r.ok === false            -> show "wrong email or password"
//     // r.migrated === true       -> now run the normal InsForge sign-in
//     // r.alreadyNative === true  -> just run the normal InsForge sign-in

import { Client } from "https://deno.land/x/postgres@v0.19.3/mod.ts";
import * as bcrypt from "https://deno.land/x/bcrypt@v0.4.1/mod.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_ANON_KEY = Deno.env.get("SUPABASE_ANON_KEY")!;
const INSFORGE_DB_URL = Deno.env.get("INSFORGE_DB_URL")!;

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: false, error: "POST only" }, 405);

  let email: string, password: string;
  try {
    ({ email, password } = await req.json());
  } catch {
    return json({ ok: false, error: "invalid JSON body" }, 400);
  }
  if (!email || !password) return json({ ok: false, error: "email and password required" }, 400);

  const db = new Client(INSFORGE_DB_URL);
  await db.connect();
  try {
    // 1. Is this an InsForge user that still needs its password backfilled?
    const { rows } = await db.queryObject<{ id: string; password: string | null }>(
      "SELECT id, password FROM auth.users WHERE lower(email) = lower($1) LIMIT 1",
      [email],
    );
    if (rows.length === 0) return json({ ok: false, error: "no such user" }, 401);

    // Already has a real hash -> nothing to migrate; let native InsForge login handle it.
    if (rows[0].password && rows[0].password.length > 0) {
      return json({ ok: true, alreadyNative: true });
    }

    // 2. Verify the plaintext against the OLD Supabase project (public token endpoint).
    const resp = await fetch(`${SUPABASE_URL}/auth/v1/token?grant_type=password`, {
      method: "POST",
      headers: {
        "apikey": SUPABASE_ANON_KEY,
        "Authorization": `Bearer ${SUPABASE_ANON_KEY}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ email, password }),
    });

    if (resp.status !== 200) {
      // 400 from GoTrue = wrong password (or unconfirmed email). Do not migrate.
      return json({ ok: false, error: "invalid credentials" }, 401);
    }

    // 3. Correct password. Hash it the way InsForge expects ($2a/$2b bcrypt) and store it.
    const hash = await bcrypt.hash(password); // default cost 10, prefix $2a$ — InsForge-compatible
    await db.queryArray(
      "UPDATE auth.users SET password = $1, updated_at = now() WHERE id = $2",
      [hash, rows[0].id],
    );

    return json({ ok: true, migrated: true });
  } catch (e) {
    return json({ ok: false, error: `bridge failure: ${e?.message ?? e}` }, 500);
  } finally {
    await db.end();
  }
});
