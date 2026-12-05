# Orbit stack — GitHub + Supabase + deploy scripts

Three layers. Only the **middle** lives in git; the **database** is remote; **secrets** stay out of git.

**Current target:** Orbit Systems Production, US East, project ref `aprspmeofvyaftsbnrry`. The checked-in `supabase/config.toml` is linked to this project. This is a routing/link setting only; it does not mean the schema migration is complete or that deployment is approved.

```
GitHub (orbit_systems)
  • orbit-phase1/2/3 SQL (source of truth, reviewable)
  • orbit-tools/manifest.json + run-orbit.ps1
  • supabase/config.toml (production project ref; no DB password)
          |
          v
Operator machine or GitHub Actions
  • ORBIT_DATABASE_URL in ignored local .env
  • OR supabase link using the checked-in project ref
          |
          v
Supabase Orbit Systems Production (US East)
  • Auth, schema, RLS, functions and storage
```

End-user apps use only the public publishable key plus each user's JWT. Never place a service-role or secret key in a client or git.

## Supabase CLI target

The repository config is already linked to the production project. Confirm the target before any CLI command that can write:

```powershell
supabase projects list
supabase status
```

Do not run `supabase db push`, `supabase migration up`, phase scripts, or any production write until the migration set has been reconciled against the live production schema and security review is complete.

## Operator database URL

Keep the Postgres connection string in a gitignored local `.env` or approved secret store. Never commit passwords, connection strings, service-role keys, or secret API keys.

## Deploy discipline

Preview and review all SQL first. Production deployment requires an explicit migration plan, verified backups, RLS/policy/function review, and post-deploy tests using authenticated user JWTs (not service role).

`orbit_systems_core` is currently an empty repository; there are no application backend destinations to update there yet.
