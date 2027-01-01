# Deployment: Contabo VPS + k3s

Status: **in progress.** Vercel still serves production until the cutover
step at the bottom. Supabase is unchanged throughout.

## What exists now

- `webapp/Dockerfile`: the production image (static build + unprivileged
  nginx on port 8080). Supabase URL and anon key are read at container
  start from `SUPABASE_URL` / `SUPABASE_ANON_KEY`, not baked in.
- `.github/workflows/webapp-ci.yml`: on every PR and push to main, builds
  that image and runs the Playwright suite against it, with a throwaway
  local Supabase loaded from `supabase-edge/local-test/schema-baseline.sql`.
  On main, the image that passed is pushed to GHCR.
- `deploy/contabo/bootstrap.sh`: one-time server setup (not yet run).

Try the image locally:

```bash
docker build -t billskills-webapp webapp
docker run --rm -p 8080:8080 \
  -e SUPABASE_URL=http://127.0.0.1:54321 -e SUPABASE_ANON_KEY=<local anon key> \
  billskills-webapp
```

## Setting up the VPS (once)

1. Order a Contabo VPS with **Ubuntu 24.04**. 4 vCPU / 8 GB is plenty for
   k3s plus this app plus per-PR previews.
2. Add your SSH public key (Contabo panel, or `ssh-copy-id root@<ip>`).
3. Pick the hostname and create its DNS A record pointing at the VPS IP.
4. Copy and run the bootstrap:
   ```bash
   scp deploy/contabo/bootstrap.sh root@<ip>:
   ssh root@<ip> 'LE_EMAIL=<you> DOMAIN=<hostname> bash bootstrap.sh'
   ```

The Kubernetes API port (6443) stays closed to the internet; use the SSH
tunnel the script prints.

## Keeping the schema baseline current

CI builds its database from `schema-baseline.sql`, a structure-only dump of
the live `public` schema (no rows). After applying a new
`supabase-edge/multiuser-NN-*.sql` to live, refresh it in the same PR:

```bash
supabase-edge/local-test/dump-schema.sh
cp supabase-edge/local-test/.schema/live-schema.sql supabase-edge/local-test/schema-baseline.sql
```

## Still to do

- Helm chart, deploy job, per-PR preview namespaces, rollback (needs the cluster).
- Cutover: add the new origin to Supabase Auth redirect URLs and
  `GMAIL_REDIRECT_URIS`, switch DNS, then retire the Vercel project.
