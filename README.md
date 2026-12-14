# Postgres 17 + PostGIS + pgRouting + pgvector + pg_partman + pg_cron + pg_hint_plan

Postgres 17 image with [PostGIS](https://postgis.net/) for spatial data, [pgRouting](https://pgrouting.org/) for network routing, the [pgvector](https://github.com/pgvector/pgvector) vector similarity extension, the [pg_partman](https://github.com/pgpartman/pg_partman) partition management extension, the [pg_cron](https://github.com/citusdata/pg_cron) job scheduler, and [pg_hint_plan](https://github.com/ossc-db/pg_hint_plan) for SQL comment hints. The image configures `shared_preload_libraries`, sets a default `cron.database_name`, and creates the extensions during cluster initialization so they are ready immediately.

This is the PostgreSQL 17 sibling of [postgres18-partman-cron](https://github.com/Teams-Work-Ltd/postgres18-partman-cron), with PostGIS and pgRouting added.

The extension versions match [Amazon RDS for PostgreSQL 17.9-R2](https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-extensions.html), so local development and tests behave like production. PostgreSQL itself is 17.10, the version Wolfi packages.

## What's inside

- Base image: [Wolfi](https://github.com/wolfi-dev) (`cgr.dev/chainguard/wolfi-base`), with PostgreSQL 17 installed from Wolfi packages
- Wolfi does not package these extensions for PostgreSQL 17 at the RDS versions. The image compiles them in separate build stages from upstream archives, each checked against a SHA-256 build argument. The runtime image contains no build tools.

| Extension | Version | Build arguments |
|---|---|---|
| PostGIS | 3.5.6 | `POSTGIS_VERSION`, `POSTGIS_SHA256` |
| pgRouting | 3.6.3 | `PGROUTING_VERSION`, `PGROUTING_SHA256` |
| pgvector | 0.8.1 | `PGVECTOR_VERSION`, `PGVECTOR_SHA256` |
| pg_partman | 5.2.4 | `PG_PARTMAN_VERSION`, `PG_PARTMAN_SHA256` |
| pg_cron | 1.6.7 | `PG_CRON_VERSION`, `PG_CRON_SHA256` |
| pg_hint_plan | 1.7.1 | `PG_HINT_PLAN_VERSION`, `PG_HINT_PLAN_SHA256` |

- PostGIS is built with GEOS, PROJ, GDAL (raster), JSON-C, protobuf-c (vector tiles) and libxml2. It includes every PostGIS extension RDS offers. SFCGAL (`postgis_sfcgal`) is left out because RDS does not offer it.
- GDAL accounts for about 400 MB of the image, because Wolfi's GDAL package pulls in Apache Arrow, gRPC and HDF5. Without raster support the image would be about 400 MB instead of about 830 MB.
- The build stages record which Wolfi packages provided the libraries each extension links against, and the runtime stage installs those same packages. The build fails if any extension library has an unresolved dependency.
- The docker-library `docker-entrypoint.sh`, so the usual `POSTGRES_*` environment variables and `/docker-entrypoint-initdb.d` work as they do with the official image
- Same postgres uid/gid (999), `PGDATA` (`/var/lib/postgresql/data`) and volume path (`/var/lib/postgresql/data`) as the official Debian `postgres:17` image
- `docker-entrypoint-initdb.d` helpers that:
  - Set `shared_preload_libraries = 'pg_cron,pg_stat_statements,pg_hint_plan'` and `cron.database_name = 'postgres'`
  - Install `postgis` and `vector` in the target DB and `template1`
  - Create a `partman` schema and install `pg_partman` (in the target DB and `template1`)
  - Install `pg_stat_statements` in the target DB
  - Install `pg_cron` in the `postgres` database so the background worker is available immediately

## Usage

### Build locally

```bash
docker build -t ghcr.io/<owner>/<repo>:local .
```

To change an extension version, supply both its version and SHA-256 build arguments, for example `--build-arg POSTGIS_VERSION=<version> --build-arg POSTGIS_SHA256=<archive-sha256>`. Use a pg_hint_plan release for PostgreSQL 17 (tags named `REL17_*`).

### Run

```bash
docker run --rm \
  -e POSTGRES_PASSWORD=postgres \
  -p 5432:5432 \
  -v pgdata:/var/lib/postgresql/data \
  ghcr.io/<owner>/<repo>:local
```

The initialization scripts will:

1. Set `shared_preload_libraries = 'pg_cron,pg_stat_statements,pg_hint_plan'`
2. Set `cron.database_name` to `postgres`
3. Create the `partman` schema and install the extensions

### PostGIS

The core `postgis` extension is installed in the target database and `template1`. The other PostGIS extensions are available but not installed, as on RDS. Add them where needed:

```sql
CREATE EXTENSION postgis_raster;
CREATE EXTENSION postgis_topology;
CREATE EXTENSION postgis_tiger_geocoder CASCADE;
CREATE EXTENSION address_standardizer;
CREATE EXTENSION address_standardizer_data_us;
```

GDAL raster drivers and out-of-database rasters are disabled by default, as in upstream PostGIS. Enable them with the `postgis.gdal_enabled_drivers` and `postgis.enable_outdb_rasters` settings if you need them.

### pgRouting

pgRouting is available but not installed, as on RDS. It finds paths through a graph of nodes and edges, for example sites joined by lanes. Add it where needed:

```sql
CREATE EXTENSION pgrouting;
```

### SQL comment hints

Comment hints work in every database without `CREATE EXTENSION pg_hint_plan`:

```sql
EXPLAIN SELECT /*+ SeqScan(e) */ * FROM events e WHERE id = 42;
```

The hint uses the table alias from the query. The optional hint table requires `CREATE EXTENSION pg_hint_plan` in each database where it is needed, and `pg_hint_plan.enable_hint_table=on`. The image leaves the hint table disabled.

An explicit command-line `shared_preload_libraries` setting replaces the image default. Include `pg_hint_plan` in that list to keep hints enabled. For example, append these arguments after the image name:

```bash
postgres -c shared_preload_libraries=pg_cron,pg_stat_statements,pg_hint_plan,auto_explain
```

### Creating extensions in additional databases

Because `postgis`, `pg_partman` and `pgvector` are installed in `template1`, any database created after the initial cluster will inherit them.

`pg_cron` lives in the `postgres` database. To schedule a job that runs in another database, use `cron.schedule_in_database`:

```sql
SELECT cron.schedule_in_database('partman-maintenance', '*/15 * * * *', 'CALL partman.run_maintenance_proc()', 'appdb');
```

To add an extension to an existing database, run for example:

```sql
CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
```

## Using existing volumes

Existing PostgreSQL 17 volumes can be reused, including volumes from the official Debian `postgres:17` image. This does not perform a PostgreSQL major-version upgrade.

The image installs the PostgreSQL 17 version that Wolfi packages, currently 17.10. Data directories are compatible across PostgreSQL 17 minor versions, so volumes from a newer 17.x image also start.

On existing volumes, startup reads the effective preload configuration and adds `pg_hint_plan` to the server arguments, preserving other libraries. It does not write that addition to the volume. This also works with `PG_AUTO_UPGRADE=false`. Explicit command-line preload settings take precedence and must include `pg_hint_plan` to enable hints.

Volumes created by another image do not get `pg_cron` in their preload list or the bundled extensions installed, because the initialization scripts only run on empty volumes. To use `pg_cron`, add it to `shared_preload_libraries` with `ALTER SYSTEM`, set `cron.database_name`, restart, then run `CREATE EXTENSION pg_cron`. Create the other extensions with `CREATE EXTENSION` as shown above.

On start, `docker-upgrade-entrypoint.sh` compares a stamp in `PGDATA` against the image's libc, Postgres and extension versions. When they differ, it starts a socket-only temporary server and, in every database:

1. If the libc collation version changed, checks every btree index that uses a libc collation with `amcheck`, reindexes any that fail, then refreshes the recorded collation versions (this clears the `collation version mismatch` warning)
2. Runs `ALTER EXTENSION ... UPDATE` for any extension older than the version in the image

It then writes the stamp and starts Postgres normally, so later starts skip the check. If any step fails, it logs a warning, starts Postgres anyway and retries on the next start. Set `PG_AUTO_UPGRADE=false` to turn it off.

For volumes initialized with another image, the automatic preload addition leaves the original configuration available for rollback. Extension upgrades are not reversed, and the older image may log warnings about newer extension or collation versions. Test rollback before relying on it.

Volumes initialized with this image store `pg_cron` and `pg_hint_plan` in their preload list. Before using an image that lacks those libraries, remove them from that persisted list.

## GitHub Actions workflow

The workflow in `.github/workflows/build-and-push.yml`:

- Triggers on pushes/PRs touching Docker-related files, tests or workflows (including git tags), weekly on Monday, plus manual dispatch
- Builds `linux/amd64` and `linux/arm64` once each, on matching native Blacksmith runners, and tests each image: fresh installations, extension versions against RDS, PostGIS, raster and pgRouting functions, moving a volume from the official `postgres:17` image, restarts, rollback, actual comment hints and custom preload settings
- Outside pull requests, pushes each tested image to GitHub Container Registry (GHCR) by digest, then joins the two into multi-arch tags: branch, git tag, SHA, and the Postgres major version read from `ARG PG_MAJOR` in the `Dockerfile`
- Pull requests build and test only; they publish nothing

The weekly run refreshes `main`, `17` and the SHA tags with the latest Wolfi packages. Release tags such as `v1.0.0` are only built when the git tag is pushed, so cut a new release to ship security fixes to consumers that pin a version.

The weekly run does not change extension versions. Those are compiled from the versions set in the `Dockerfile`, so bump them by hand when your RDS version changes.

Secrets required: none beyond the default `GITHUB_TOKEN` for pushing to GHCR.

### Releasing a new image

1. Check the [RDS for PostgreSQL 17 extension versions](https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-extensions.html) for the RDS version you run. Update the matching version and SHA-256 build args in the `Dockerfile` (for example `POSTGIS_VERSION` and `POSTGIS_SHA256`).
2. Mirror the change in the `README.md` and in `RDS_VERSIONS` in `tests/fresh.sh`, so the documented defaults and the version test stay in sync.
3. Build and test the image locally:

```bash
# Repeat for linux/amd64 and linux/arm64.
export DOCKER_DEFAULT_PLATFORM=linux/arm64
docker buildx build --platform "$DOCKER_DEFAULT_PLATFORM" --load -t postgres17-extensions:test .
for script in docker-upgrade-entrypoint.sh docker-entrypoint-initdb.d/*.sh tests/*.sh; do
  bash -n "$script" || exit
done
tests/fresh.sh postgres17-extensions:test
tests/upgrade.sh postgres17-extensions:test postgres:17-trixie
tests/preload.sh postgres17-extensions:test
```

4. Commit and push the changes to `main` (or open a PR). The GitHub Actions workflow will build and push the GHCR tags automatically when the branch merges.
5. Create an annotated git tag that reflects the release (for example `git tag -a v1.0.0 -m "Release 1.0.0" && git push origin v1.0.0`). The workflow runs for tag pushes and publishes an image tag with the exact same name (`ghcr.io/teams-work-ltd/postgres17-extensions:v1.0.0`).
6. Pull whichever tag you need locally (e.g., `docker pull ghcr.io/teams-work-ltd/postgres17-extensions:v1.0.0` or `:17`) before promoting it to other environments.

## Notes & assumptions

- The Docker host must support Buildx and multi-arch builds when reproducing the workflow locally.
- The unix socket is in `/tmp` (the Wolfi Postgres default) instead of `/var/run/postgresql`. `psql` and `pg_isready` inside the container use it automatically; only clients that mount the socket from outside the container need the new path.
- `pg_cron`'s background worker can target only one database. Update `cron.database_name` in `docker-entrypoint-initdb.d/00_configure_extensions.sh` (or replace the script) if you need a different default.
- Wolfi updates PostgreSQL 17 less often than 18. The image may lag the latest 17.x minor release until Wolfi publishes it.

## License

Released under the [MIT License](./LICENSE).
