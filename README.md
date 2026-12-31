# homelab-actions

Reusable GitHub Actions workflows that build an app's image and deploy it to my home
server, `debianhome`. An app repo needs **no deploy secrets**. Its own secrets live in the
repo's `production` environment.

## How a deploy works

1. The runner joins the tailnet as `tag:ci` through Tailscale workload identity federation.
   GitHub's OIDC token is the credential, so nothing is stored. The tailnet only accepts
   tokens from `gbrzeczek/*` repos that run **this** `deploy.yml`.
2. It bundles the app repo's `deploy/` directory and a generated `.env`, then sends both
   over Tailscale SSH as `deploy`. There is no SSH key and no known_hosts file: the tailnet
   policy decides who gets in.
3. [`scripts/homelab-deploy`](scripts/homelab-deploy) runs on the server. It comes in the
   bundle from the same commit as the workflow, so nothing is installed on the server. It:
   - creates `/opt/apps/<app>/` on the first deploy;
   - pulls the images with the job's short-lived token;
   - backs up the running app ([below](#backup-before-each-deploy)) and stops if that fails;
   - moves `current/` to `previous/` and unpacks the new bundle as `current/`;
   - runs the optional `pre-up` hook, then `docker compose up -d --wait`, then the
     optional `check` hook;
   - rolls back to `previous/` if containers aren't running, or aren't healthy when they
     define a healthcheck, within 180 s, or if `check` fails;
   - removes images that only the dropped deploy used.

## Use in an app repo

```yaml
# .github/workflows/deploy.yml
name: Deploy
on:
  push:
    branches: [main]
  workflow_dispatch:

jobs:
  build:
    uses: gbrzeczek/homelab-actions/.github/workflows/build.yml@v1
    permissions: { contents: read, packages: write }
  deploy:
    needs: build
    uses: gbrzeczek/homelab-actions/.github/workflows/deploy.yml@v1
    permissions: { contents: read, packages: read, id-token: write }
    secrets: inherit
    with:
      app: myapp
```

`secrets: inherit` makes sure the `production` environment's secrets reach the deploy job
when it runs in this (another) repository. It also passes repo-level secrets, which then end
up in `.env` too, except the skipped names below.

### `deploy/docker-compose.yml` contract

- **Image tag:** use `image: ghcr.io/gbrzeczek/myapp:${IMAGE_TAG:?}`. `IMAGE_TAG` is the
  commit SHA.
- **Compose project name:** always `<app>`. Volumes are named `<app>_<volume>`, which stays
  stable across deploys.
- **No bind mounts relative to the compose file.** Each deploy gets a fresh `current/`, so
  `./data` would be left behind in `previous/`. Use named volumes, or
  `${APP_DIR}/data` (`APP_DIR` is `/opt/apps/<app>`). Relative paths are fine for
  read-only config files shipped in `deploy/`.
- **Secrets:** use `env_file: .env` to pass the whole environment into a service, or
  `${NAME}` to pick single values.
- **Healthchecks:** add one wherever the image can run it. The deploy waits for it and
  rolls back if it fails.
- **Limits and ports:** set `mem_limit`, and publish no `0.0.0.0` ports.

### Backup before each deploy

If the running app has `homelab.backup.*` labels, the deploy first asks the server's
`homelab-backup` service for a backup, because a rollback doesn't undo database migrations. The
job log shows the backup's ID. **If the backup fails, the deploy stops and nothing changes.**

Until the deploy ends, the service starts nothing else for the app, so nobody can restore a backup
in the middle of it. The other way round, a deploy waits (up to an hour) for a backup or restore
that is running.

Apps without these labels, and first deploys, go ahead without a backup.

To deploy anyway, for example when the new version is what fixes the backup, set the *variable*
`HOMELAB_SKIP_BACKUP` to `true` in the app's `production` environment and re-run. The job shows a
warning until you remove it.

### Hooks (optional)

Scripts in `deploy/hooks/`, run with bash from the deploy directory. They get `APP`,
`IMAGE_TAG`, `COMPOSE_PROJECT_NAME` and `COMPOSE_FILE`, so a plain `docker compose exec …`
works inside them.

| Hook | Runs | If it fails |
|---|---|---|
| `pre-up` | after the pull and the backup, before anything running changes. `DOCKER_CONFIG` holds the registry login, for pulling images compose doesn't know about. | The deploy stops; nothing changed. |
| `check` | after `up --wait`. Use it for a smoke test. | Rolls back to `previous/`. |

### `.env`

Built from the **`production` environment** (input `environment`) of the app repo:

- all of its variables and secrets;
- repo-level variables are included too, because GitHub merges them into `vars`;
- repo-level secrets only with `secrets: inherit` (recommended above). Keep app secrets in
  the environment anyway.

**Variables are not secret.** GitHub prints a step's environment in the job log, so every
*variable* of the environment shows up in plain text there (secrets are masked). For a public
repo, that log is public: keep anything private, such as e-mail addresses or IPs, as a secret,
not a variable.

Skipped names: `github_token`, anything starting with `DEPLOY_`, `TS_`, `ACTIONS_` or
`HOMELAB_`, and the reserved `IMAGE_TAG` and `APP_DIR`. Values that contain a newline or a
single quote fail the job.

### Inputs

| Workflow | Input | Default |
|---|---|---|
| deploy | `app` (required) | — |
| deploy | `deploy-dir` | `deploy` |
| deploy | `compose-file` | `docker-compose.yml` (relative to `deploy-dir`) |
| deploy | `environment` | `production` |
| deploy | `host` | `debianhome` |
| build | `image` | repo name |
| build | `context` / `file` / `target` / `build-args` | `.` / `<context>/Dockerfile` / last stage / none |
| build | `push` | `true` |

## On the server

| Path | Contents |
|---|---|
| `/opt/apps/<app>/current/` | the running deploy: compose file, shipped files (world-readable, so containers running as any user can read mounted config), `.env` (mode 600) |
| `/opt/apps/<app>/previous/` | the deploy before it |
| `/opt/apps/<app>/failed/` | the last bundle that failed and was rolled back |

Manual rollback:

```bash
cd /opt/apps/<app> && mv current x && mv previous current && mv x previous
docker compose -p <app> --project-directory current -f current/docker-compose.yml up -d --wait
```

## Testing

`test/homelab-deploy.sh` runs the server script against real Docker, with a stand-in for the
backup service. It needs Linux, and is part of CI.

## Releasing

Callers pin `@v1`. After a change, move the tag:

```bash
git tag -f v1 && git push -f origin v1
```

Tailscale setup (policy, `tag:server`, federated identity): see `docs/tailscale.md` in the
private `homelab` repo.
