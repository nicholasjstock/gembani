# A gembani machine in a container

`gembani work` and its bundled Paneyard in a container, as an unprivileged user, so the jobs it runs cannot see or
touch the host's processes (`pkill -f puma` in a job kills the container's, nothing else). A `postgres` service in the
same compose project gives the projects' tests a database server of their own.

What it does not have: `network_mode: host`, published ports, the host's PID namespace, the docker socket, privileged
mode, capabilities (all dropped), or any host directory (nothing is mounted). Credentials live only in named volumes.

All commands run in this directory. Image: Ubuntu 24.04 by digest with packages from one day's snapshot archive
(as `../Dockerfile`), Ruby, git, gh, psql, the Claude CLI pinned (`CLAUDE_VERSION`), optionally Codex.

## First time

```sh
docker compose build
docker compose run --rm worker gembani login https://factory.example.com --no-browser --name my-machine
```

`login` prints an address and a code: open it in any browser, sign in with GitHub and approve. Then GitHub and Claude:

```sh
docker compose run --rm worker gh auth login --web --git-protocol https   # code to enter at github.com/login/device
docker compose run --rm worker gh auth setup-git
docker compose run --rm worker claude-login                                # no browser here: see below
docker compose up -d
```

`claude-login` (as `../claude-login`) prints Claude's sign-in address and asks for the code the page gives: type it
at the prompt, it is not shown. Skip it with `WITH_CLAUDE=0`, or use `claude auth login` yourself. Before `login`, `docker
compose up -d` is safe: the container says it is not signed in and waits; `docker compose restart worker` after signing in.

Credentials are in the volumes `config` (`~/.config/gembani`, the machine's token), `gh`, `claude` and `codex`; never in the
image, the compose file or the logs. Set `GEMBANI_MACHINE_NAME` for the container's hostname.

## Day to day

```sh
docker compose logs -f worker                       # what it says
docker compose exec worker gembani status           # jobs, versions
docker compose exec worker gembani update           # newer gembani (kept in the volume), then: docker compose restart worker
docker compose build --pull && docker compose up -d # newer image (tools, Claude); the volumes, clones and sign-ins stay
docker compose down                                 # stop; the volumes stay
```

`work` is the container's main process (`restart: unless-stopped`). It needs no service install: `gembani work --install`
(systemd) does not apply, and the container does not open browsers. gembani's own copy is seeded into the `data` volume,
so `gembani update` survives a rebuild; to go back to the image's, remove `~/.local/share/gembani/bin/gembani` there.
Paneyard is downloaded into the volume the first time `work` starts.

Volumes: `data` (`~/.local/share/gembani`: Paneyard, the machine's clones, job worktrees), `state`
(`~/.local/state/gembani`), `config`, `gh`, `claude`, `codex`, and `pgdata`.

## Remove it

```sh
docker compose run --rm worker gembani logout   # revokes the token on the server (or revoke it on the Machines page)
docker compose down -v                          # containers, network and every volume: sign-ins and clones are gone
docker rmi gembani-worker
```

## Limits and settings

Put these in `.env` here (git-ignored), or the environment: `WORKER_MEMORY` (8g), `WORKER_CPUS` (4), `WORKER_PIDS` (4096),
`POSTGRES_MEMORY` (2g), `POSTGRES_PASSWORD` (gembani: the database is reachable only from this project's network),
`GEMBANI_WORKER_IMAGE`, `WITH_CLAUDE`, `CLAUDE_VERSION`, `WITH_CODEX`/`CODEX_VERSION` (Codex needs `nodejs npm` in
`EXTRA_PACKAGES`), and the extension settings below.

## The database

The worker has `PGHOST=postgres`, `PGUSER`, `PGPASSWORD` (and `DATABASE_URL`, for your own shell: gembani's Paneyard does
not pass `DATABASE_URL` to jobs, so a job's tests use `PG*`). The user is a superuser, so tests can create their databases.
`docker compose exec worker psql -c 'select 1'` tries it.

## Extending the image

gembani knows nothing of your projects' toolchains. Three generic hooks, applied when the image is built:

- `EXTRA_PACKAGES="build-essential libpq-dev"`: apt packages, from the same snapshot.
- `extra/root.sh`: a script run as root (apt is ready). `extra/user.sh`: run afterwards as the machine's user, in its home.
  Both git-ignored. `EXTRA_ENV="NAME=value ..."` sets variables for them.
- Anything else: `docker compose run --rm worker bash`, but that is lost on rebuild; use the scripts.

Worked example, a Rails app on Ruby 3.3.6 with PostgreSQL:

```sh
cp examples/rails-postgres/root.sh examples/rails-postgres/user.sh extra/
echo 'EXTRA_ENV=RUBY_VERSION=3.3.6' >> .env
docker compose build && docker compose up -d
```

`root.sh` installs build tools and `libpq-dev`; `user.sh` installs rbenv, Ruby and Bundler. A job's test run then
uses `PG*` to reach the compose `postgres`, e.g. `bin/rails db:prepare && bin/rails test`. Edit both to taste (Node via
nvm, another version manager); change `EXTRA_ENV`, rebuild.
