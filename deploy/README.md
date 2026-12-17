# Deploying EnvShare

One environment: **production**, at `https://envshare.teamdevapps.com`, on SERVER_5 in `~/apps/envshare/production/`.
A push to `main` deploys it (`.github/workflows/deploy.yml`). `develop` and pull requests only build and smoke-test the image (`ci.yml`).

Storage is self-hosted: Redis plus [serverless-redis-http](https://github.com/hiett/serverless-redis-http) (SRH),
which gives the app's `@upstash/redis` client the Upstash REST API it expects. Nothing goes to Upstash.
Secrets are encrypted in the browser, so Redis holds only ciphertext under `envshare:<id>`, with a TTL.

## How a release works

1. The workflow builds the image with `BASE_URL`, runs `deploy/smoke.sh` on it (home page, store → load once → 404, non-root),
   and pushes `hermben/envshare:production-<sha7>-<timestamp>` plus the moving `:production` tag.
2. It sends `deploy/release.sh` over SSH with the image digest. On the server the script pulls the digest,
   snapshots Redis to `backups/` (keeps 20), writes `ENVSHARE_IMAGE=<digest>` to `.release.env`, and runs `docker compose up -d --wait`.
3. If the app does not become healthy, the script puts the previous digest back and starts it again.
   It keeps the current and previous `hermben/envshare` images and removes older ones. Other images are left alone.

## One-time setup (operator)

### Server (SERVER_5)

```bash
mkdir -p ~/apps/envshare/production && cd ~/apps/envshare/production
# Copy deploy/compose.yml from this repo to compose.yml here.
cat > .env <<EOF
ENVSHARE_PORT=<free 4000+ port from the Server 5 Notion table>
SRH_TOKEN=$(openssl rand -hex 32)
EOF
chmod 600 .env
docker login   # an account that can pull hermben/envshare
```

The release script creates `data/` and `backups/`. Changes to `compose.yml` in the repo don't reach the server by themselves:
copy them by hand.

### nginx

`/etc/nginx/sites-available/envshare.teamdevapps.com`, using the same `*.teamdevapps.com` wildcard certificate paths as the
server's other vhosts:

```nginx
server {
    listen 80;
    server_name envshare.teamdevapps.com;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl http2;
    server_name envshare.teamdevapps.com;

    ssl_certificate     /etc/letsencrypt/live/<wildcard-cert>/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/<wildcard-cert>/privkey.pem;

    client_max_body_size 1m;

    location / {
        proxy_pass http://127.0.0.1:<ENVSHARE_PORT>;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

Then `ln -s` it into `sites-enabled`, `nginx -t`, `systemctl reload nginx`.
If SERVER_5 doesn't have the wildcard certificate yet, issue it there with the Cloudflare DNS-01 challenge, or run `certbot --nginx -d envshare.teamdevapps.com`.

### DNS

In Cloudflare, add an `A` record `envshare` → SERVER_5's address.

### GitHub

In `teamdevapps/envshare` → Settings → Environments, create `production`:
- Deployment branches: `main` only. Required reviewers: on.
- Secrets: `DEPLOY_HOST`, `DEPLOY_USER` (`root`), `DEPLOY_SSH_KEY` (a dedicated ed25519 key whose public half is in the server's
  `authorized_keys`), `DEPLOY_KNOWN_HOSTS` (`ssh-keyscan -t ed25519 <host>`, checked against the server), `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN`.

### Notion

Add the port to the "Server 5 Configuration" table.

## Rollback

On the server, put an earlier digest in `.release.env` and restart:

```bash
cd ~/apps/envshare/production
docker image ls --digests hermben/envshare     # the previous one is kept locally
echo 'ENVSHARE_IMAGE=hermben/envshare@sha256:<previous>' > .release.env
docker compose --env-file .env --env-file .release.env -f compose.yml up -d --wait
```

To restore data: stop `redis`, replace `data/` contents with a `backups/dump-*.rdb` copied to `data/dump.rdb`
(remove `data/appendonlydir`, or Redis loads the AOF instead), then start it again.

## Try it locally

```bash
docker build -t envshare:local --build-arg BASE_URL=http://localhost:4999 .
deploy/smoke.sh envshare:local
```
