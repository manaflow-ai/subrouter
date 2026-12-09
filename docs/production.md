# Production readiness

Use this checklist before putting a shared Subrouter on a tailnet or a public-facing VM.

## Listener

- Bind public/shared servers to the tailnet address or a private network. Avoid raw internet exposure.
- Keep `/_subrouter/health` unauthenticated for liveness checks.
- Use `/_subrouter/ready` for readiness checks. It returns 503 while the process is draining.
- Set `SUBROUTER_ADMIN_TOKEN` for any non-loopback listener. Sensitive admin endpoints then require `Authorization: Bearer <token>` or `X-Subrouter-Admin-Token: <token>`.
- Set a distinct `SUBROUTER_ACCOUNT_IMPORT_TOKEN` for account onboarding. It authorizes only `GET` and `POST /_subrouter/account-import`; it cannot read admin APIs or proxy traffic.
- Credential transfer uses authenticated HTTP `GET` and `POST`, never SSH, SCP, or gcloud.

## HTTPS with direct TCP connections

An HTTP reverse proxy replaces the TCP peer address with its own. Use direct
TLS when the server needs the original peer address for tailnet identity or
request attribution. Supply a certificate for the server's DNS name and its
private key when starting the server:

```sh
subrouter serve --addr "<tailnet-address>:31415" \
  --tls-cert-file /path/to/fullchain.pem --tls-key-file /path/to/key.pem
sr server add team --url "https://<server-dns-name>:31415"
```

The supervised worker socket uses plaintext HTTP for internal readiness and
handoff. These flags are for direct serving and are rejected on a supervised
worker. Clients and readiness probes must use the DNS name on the certificate
and trust its issuer. For a Tailscale DNS name, obtain the certificate with
`tailscale cert`. Keep the key file readable only by the server user. The server loads
the certificate at startup, so restart or replace the serving worker after
renewal. The private local Unix socket continues to use HTTP.

## Linux install

```bash
ADMIN_TOKEN="$(openssl rand -hex 32)"
IMPORT_TOKEN="$(openssl rand -hex 32)"
sudo sr install-systemd \
  --addr 0.0.0.0:31415 \
  --admin-token "$ADMIN_TOKEN" \
  --account-import-token "$IMPORT_TOKEN"
```

Store the same token in local server config for CLI management:

```bash
sr server add team \
  --url http://100.64.0.1:31415 \
  --admin-token "$ADMIN_TOKEN" \
  --account-import-token "$IMPORT_TOKEN" \
  --default
```

`install-systemd` preserves existing admin and account-import tokens when their flags are omitted. `/etc/default/subrouter` is written with mode `0600`.

## Codex account host claims

OAuth refresh tokens are single use. If the same account state is copied to a second live server, both hosts redeem the same token and the account is burned with `refresh_token_reused` until someone signs in again.

To guard against that, give each server a stable, unique name in `/etc/default/subrouter` and restart:

```bash
SUBROUTER_HOST_ID=team-east-1
```

On startup the server stamps that name onto every Codex OAuth account. From then on, any process whose `SUBROUTER_HOST_ID` differs, or is unset, refuses to refresh those accounts or export them with `sr switch`. The server fails over to other accounts instead of racing the owner.

- Export the same value in shells that run `sr` against this host's account store, or those commands are refused too.
- Keep the name stable. Renaming the host or removing the variable locks every claimed account until the old name is restored or each account is signed in again.
- To move an account, stop serving it on the old host and add it again on the new one with `sr add codex`, `sr server sync --email <email>` or `sr server login`. A fresh login starts a new chain, and the claim moves with it.

Nothing is stamped while `SUBROUTER_HOST_ID` is unset, so hosts that never set it are unaffected.

## Docker

Use [`deploy/docker/compose.yaml`](../deploy/docker/compose.yaml) for local-account or cmux.com team mode. Both profiles run non-root on a read-only root filesystem, mount credentials as Docker secrets, bind loopback by default, and enforce a 256 MiB memory limit. See [`deploy/docker/README.md`](../deploy/docker/README.md).

## Transcripts

Transcript recording is off by default because it stores full request and response payloads and can grow quickly. For a shared server, only enable it with cloud upload and local cleanup:

```bash
sudo sed -i 's|^SUBROUTER_TRANSCRIPTS=.*|SUBROUTER_TRANSCRIPTS=/var/lib/subrouter/transcripts|' /etc/default/subrouter
sudo sed -i 's|^SUBROUTER_TRANSCRIPT_ARGS=.*|SUBROUTER_TRANSCRIPT_ARGS="--transcripts=/var/lib/subrouter/transcripts"|' /etc/default/subrouter
sudo sed -i 's|^SUBROUTER_EXTRA_ARGS=.*|SUBROUTER_EXTRA_ARGS="--transcript-gcs-uri=gs://<bucket>/<prefix> --transcript-gcs-sync-interval=5m --transcript-gcs-sync-timeout=30m --transcript-local-retention=24h --transcript-max-local-bytes=2GiB"|' /etc/default/subrouter
sudo install -d -o subrouter -g subrouter -m 0750 /var/lib/subrouter/transcripts
sudo systemctl restart subrouter
```

Local cleanup runs only after a successful GCS sync. Before deleting a local transcript, Subrouter copies it to an immutable object under the destination `_archive/` prefix.

## Draining

Before replacing a process, ask it to drain:

```bash
curl -fsS -X POST http://127.0.0.1:31415/_subrouter/drain
curl -fsS http://127.0.0.1:31415/_subrouter/drain-status
```

Drain mode rejects new proxy sessions but allows active sessions to continue. This is enough for a controlled shutdown, but it does not keep the listener available for new clients while the old process drains.

## Upgrades

Current production-safe behavior:

- SIGTERM/SIGINT switches the process into drain mode.
- The HTTP server waits up to `--shutdown-timeout` for in-flight proxy requests to finish.
- systemd units use `TimeoutStopSec=10min`.
- On macOS, `subrouter supervise` owns the stable client listener and starts workers on inherited private sockets. Give it an explicit `--local-data-socket` beneath a current-user-owned mode-0700 directory. The v2 binding pins that mode-0600 socket's kernel identity, and every new connection mutually proves the selected store before credential-bearing traffic can use it. Public TCP and Tailscale Serve are never accepted as the v2 credential channel. A v1/direct daemon retains its legacy loopback attestation only for rolling compatibility. `POST /_subrouter/upgrade` starts and health-checks the replacement worker, routes new connections to it, and keeps every existing connection pinned to the old worker until it closes.
- The supervisor binary is installed separately and is not replaced by routine worker updates.
- SIGTERM/SIGINT closes the supervisor listener, waits up to `--drain-timeout` (default `10m`) for accepted connections, then stops its workers.

The macOS updater and one-time LaunchDaemon migration scripts live in `deploy/macos/`. Run the migration without `--activate` first to prepare and validate the supervised plist. Activation is the last upgrade that replaces the public listener; later worker upgrades do not restart the supervisor.

## Launch checks

Run these before announcing a shared server:

```bash
curl -fsS http://<server>:31415/_subrouter/health
curl -fsS http://<server>:31415/_subrouter/ready
sr server status team
```

These client-side checks are the launch gate. Infrastructure operators can inspect the service journal or Cloud Logging separately, but ordinary users never need shell access to the VM.

### Deployment visibility

`/_subrouter/health` includes a `build` object (version, commit, build time, and
link-time provenance), the current `release` rollout state, and hourly
`recovery_counters` per provider. Release builds stamp `origin/main`; binaries
built from a checkout report `local-build`. `sr status` renders the same rollout,
provenance, client/server version warning, and recovery counters, while `sr
doctor` turns version and provenance drift into checks.
