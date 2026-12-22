# GC2 Docker

This repository provides a Docker-based setup for running the GC2 stack with FrankenPHP (Caddy), 
PostgreSQL/PostGIS, Redis and Elasticsearch.

It includes two app services (HTTP and WebSocket), a Postgres/PostGIS database, Elasticsearch for search and Redis for caching.

After installation, you can access the system with the CLI:

```bash
npm install -g @mapcentia/gc2-cli
gc2 connect http://localhost:81
gc2 login
```
See [Getting started](https://gc2.io/docs/start) for more details.

## Prerequisites
- Docker Desktop or Docker Engine + Docker Compose v2
- Npm and Node.js for the CLI

## Quick start
1. Clone this repository
2. (Optional) Review and adjust environment variables in `conn.env`
3. Build and start the stack:
   - Development (build from local Dockerfile):
     - `docker compose up --build -d`
4. Wait for builds to complete (first run can take several minutes)
5. Access services:
   - Web (FrankenPHP/Caddy → app): http://localhost:81/
   - Event (WebSocket service): ws://localhost:82/

To stop: `docker compose down`

## Configuration
- Environment variables: `conn.env`
  - POSTGRES_HOST=gc2-postgres
  - POSTGRES_DB=mydb
  - POSTGRES_USER=mydb
  - POSTGRES_PORT=5432
  - POSTGRES_PASSWORD=1234
  - POSTGRES_PGBOUNCER=false
- Web server: `CaddyFile` (used by FrankenPHP in the `http` service)
- App config overrides: `conf/App.php`, `conf/Connection.php` are copied into the image during build

If you change `conn.env`, `conf/App.php` or `conf/Connection.php` re-create containers: 
`docker compose up -d` (add `--build` if Dockerfile or conf changes).

## Data persistence
By default, Postgres container storage is ephemeral. 
To persist data across `down`/recreate, uncomment the volume in `docker-compose.yml` under `postgres`:

```
  postgres:
    ...
    volumes:
      - pgdata:/var/lib/postgresql/data

volumes:
  pgdata:
```

After enabling, run `docker compose up -d` again.

## Troubleshooting
- First build is slow: it compiles native tools and Node modules. Subsequent builds are cached.
- Port conflicts:
  - Change `81:80` (HTTP) or `82:80` (WS) in `docker-compose.yml` if those host ports are in use.
- Database connection issues:
  - Confirm `POSTGRES_*` values in `conn.env`.
  - `docker compose ps` to see container health/status.
  - `docker compose logs gc2-postgres` to inspect database logs.
- Rebuild after changing app config or PHP settings: `docker compose up --build -d`.

# GC2 Database Install System

Below explains how to use the GC2 database installer at `http://localhost:81/install/`. It helps you:

- Verify the environment and list available PostgreSQL databases.
- Install required PostGIS extensions and the GC2 `settings` schema into a selected database.
    - The settings schema is the only required schema for GC2 to work. The installer doesn't change anything else in the database.
- Create the global `mapcentia` user database and `gc2scheduler` database (if missing) and run their migrations.
- Elevate PostgreSQL credentials when necessary (insufficient privileges or connection failures).
- Create the owner user for a newly prepared database.

## Configuration and credentials
The installer uses connection parameters from environment variables (preferred) or
`app/conf/Connection.php` as a fallback. 

If the configured credentials lack privileges to create extensions, schemas, or databases,
the installer will show a form where you can enter elevated PostgreSQL credentials
(typically a superuser or a role with the required rights).
Your inputs are used only for the current operation and page reload.

## Pages and workflow
### 1) Index (overview):
Open in your browser: `http://localhost:81/install`

What it does:
- Displays PHP mode (FrankenPHP).
- Checks write access to `app/tmp`.
- Lists PostgreSQL databases and, for each non-system DB, indicates:
    - PostGIS: OK / Missing
    - GC2 settings schema: OK / Missing
- If `mapcentia` database is missing, shows a warning with a button to create it (`http://localhost:81/userdatabase.php`).
- For databases missing requirements, shows an “Install” action that links to `http://localhost:81/prepare.php?db=<name>`.

System databases that are ignored by the prepare action include: `template0`, `template1`, `postgres`, `mapcentia`, `rdsadmin`.


### 2) Prepare a database for GC2: `http://localhost:81/install/prepare.php?db=<yourdb>`
Use this page to initialize a specific database for GC2.

Steps performed:
1) Connect to the selected database using the configured credentials. If connection fails, an elevation form is displayed to retry with different credentials.
2) Create PostGIS extensions (uses `CREATE EXTENSION postgis_raster CASCADE`).
    - If insufficient privileges (SQLSTATE `42501`), you will be prompted for elevated credentials.
3) Create the GC2 settings schema.
    - Duplicate schema (SQLSTATE `42P06`) is treated as already installed and not a fatal error.
    - Insufficient privileges (SQLSTATE `42501`) prompts for elevated credentials.
4) Run post-install SQL scripts. For each script the page shows a badge:
    - OK badges are green; the first and last scripts are highlighted in blue on success.
    - SKIP badges are grey (or red for the first/last script when they fail).
    - The first and last scripts are critical. If either fails, the page shows a red alert and a “Re-run scripts” button to retry (reloads the page). It may take a couple of re-runs.
5) On overall success (first and last scripts are OK), a green success message appears and you are prompted to create the owner user for this database:
    - Provide an email and password.
    - The user’s `name` is set to the database name.
    - This creates the owner (super) user entry within GC2.
6) On user creation success, you are prompted to change ownership of the prepared database to the created user.

You can always return to the overview with the “Back to overview” button.


### 3) Create and migrate the system databases: `public/install/systemdatabase.php?db=<name>`
`<name>` is `mapcentia` (the global user database) or `gc2scheduler` (the scheduler's jobs and run registry). Any other name gives a 404.

Opening the page only shows the state of the database. Pressing the button:
1) Creates the database if it is missing (`CREATE DATABASE ... TEMPLATE=template0`).
   - Duplicate database (SQLSTATE `42P04`) is treated as already existing.
   - Any other failure, e.g. insufficient privileges (SQLSTATE `42501`), shows the elevation form.
2) Creates the base table (`sql/createUserTable.sql` or `sql/createSchedulerTable.sql`).
3) Runs the migrations from `app/migration/Sql::mapcentia()` or `Sql::gc2scheduler()`. Each statement shows an OK or SKIP badge; SKIP normally means the change is already applied (hover the badge for the reason).
4) Checks that the required tables exist (`users`, or `jobs` and `started_jobs`). If they do not, the elevation form is shown so the run can be retried.

The page can be run again at any time, e.g. after an upgrade of GC2, to apply new migrations.


## Handled error codes and elevation prompts
The installer inspects exception codes/messages and reacts to specific SQLSTATEs:
- `42501` insufficient_privilege: Shows an elevation form to provide higher-privileged PostgreSQL credentials.
- `42P06` duplicate_schema: Treated as a non-fatal “already exists” condition during schema creation.
- `42P04` duplicate_database: Treated as a non-fatal “already exists” condition when creating `mapcentia`.
- `08006` connection_failure: When trying to connect to `mapcentia`, prompts for credentials to retry.


## Typical usage scenarios
- Fresh setup:
    1) Visit `http://localhost:81/install/index.php` and verify environment checks.
    2) If prompted, click “Create database” to create `mapcentia` and run its migrations.
    3) For each data database you want to enable for GC2, click “Install” to open `http://localhost:81/prepare.php?db=<name>` and follow the steps.
    4) After a successful prepare, create the owner user when prompted.
    5) After a successful user creation, change the ownership of the prepared database to the created user. 


## Troubleshooting
- I get insufficient privileges (SQLSTATE 42501):
    - Provide a PostgreSQL superuser or a role that can create extensions, schemas, and (for `userdatabase.php`) databases.

- The first/last post-install scripts fail in `prepare.php`:
    - Use the “Re-run scripts” button. It can take a couple of re-runs depending on ordering or dependencies.
    - Check PostgreSQL logs for the exact failing SQL.

- Connection to `mapcentia` fails (SQLSTATE 08006):
    - Ensure the DB exists and is network-accessible. Provide elevated credentials if required.

## Security notes
- Only provide elevated (superuser) credentials when necessary and in a secure environment.
- The installer uses provided credentials for the current page action; do not reuse privileged credentials for routine app operations.
- Once installation is done, consider restricting access to the `/install/` directory or removing it from publicly accessible locations.
