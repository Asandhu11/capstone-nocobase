# Clicker Sprint 6: database replication

**Developer:** Ayoola Morakinyo

**Branch:** `sprint6-Ayoola`

**Base:** `sprint5-Ayoola` (the Caddy proxy and WireGuard VPN from Sprint 5), which sits on team `main` at `e0f3c52`

## What Sprint 6 adds

The website's PostgreSQL server now has two streaming replicas. Each one is a full,
read-only copy that receives every change from the primary as it happens.

| Service | Where it runs | Address | Data on this computer |
| --- | --- | --- | --- |
| `postgres` (primary, takes all writes) | intranet | 10.0.2.30 | `./storage/db/postgres` |
| `replica-intranet` | intranet, next to the primary | 10.0.2.31 | `./storage/db/replica-intranet` |
| `replica-offsite` | the work-from-home computer, on the internet only | shares `home`, 10.0.1.30 | `./storage/db/replica-offsite` |

How it works:

- **Stream-based replication.** The primary sends its write-ahead log to each replica over a
  replication connection. Nothing is copied on a timer and no dump files are used.
- **First start.** `replication/replica.sh` copies the whole primary with `pg_basebackup`,
  then starts PostgreSQL in standby mode. Later starts reuse the copy in the bind mount and
  resume where they stopped.
- **A login just for replication.** `replication/primary-setup.sql` creates the `replicator`
  role and one replication slot per replica. The `replication-setup` service runs it on every
  start, and it changes nothing when they already exist.
- **Who may connect.** `replication/pg_hba.conf` lets the `replicator` login open replication
  connections from two addresses only: the intranet replica (10.0.2.31) and the VPN server
  (10.0.2.20).
- **Offsite over the VPN.** The work-from-home computer is on the `public` network only. The
  primary is on the `intranet` network, which has no route in or out. The only path between
  them is the WireGuard tunnel from Sprint 5, so the offsite replication is encrypted and the
  database is never published to the internet. The primary sees the offsite replica arriving
  from the VPN server's intranet address.
- **If the VPN drops.** The offsite replica keeps answering reads from its own copy. Its slot
  makes the primary keep the changes it missed (up to 1 GB), and it catches up when the tunnel
  returns.
- **Not exposed.** The offsite replica listens on localhost only. Neither replica publishes a port.

## Run and verify Sprint 6

1. Start Docker Desktop.
2. In this folder run `docker compose up -d --wait --wait-timeout 600`. The command returns
   when every service is healthy. A replica is healthy only when it is streaming.
3. Run `./scripts/verify-replication.sh`. Expected last line: `25 passed, 0 failed`. It checks that:
   - the primary shows two replicas in the `streaming` state, each on its own slot;
   - both replicas are in standby mode and refuse writes;
   - the Clicker tables and user count match on all three databases;
   - a new row written on the primary appears on both replicas;
   - the intranet replica connects from 10.0.2.31 and the offsite replica arrives through the
     VPN server (10.0.2.20), has no intranet address, and routes to the primary through `wg0`;
   - with the VPN turned off, the intranet replica still receives a new row and the offsite
     replica does not; with the VPN back on, the offsite replica catches up.

   The script writes only to its own small table, `sprint6_replication_check`.
4. Optional, by hand:
   - See the replicas from the primary:
     `docker compose exec postgres psql -U nocobase -d nocobase -c "select application_name, client_addr, state, replay_lag from pg_stat_replication"`
   - Change something in Clicker: open http://localhost:13005, sign in as `entry@clicker.test` /
     `admin123`, and record an entry. Then count the entries on each database:
     `for s in postgres replica-intranet replica-offsite; do docker compose exec -T $s psql -U nocobase -d nocobase -Atc 'select count(*) from "entryRecords"'; done`
     All three print the same number.
   - Try to write on a replica:
     `docker compose exec replica-offsite psql -U nocobase -d nocobase -c "create table t (id int)"`
     PostgreSQL answers `cannot execute CREATE TABLE in a read-only transaction`.
5. `./scripts/verify-proxy.sh` from Sprint 5 still passes (`32 passed, 0 failed`).

| Host path | Contents |
| --- | --- |
| `./replication/primary-setup.sql` | Replication login and slots on the primary |
| `./replication/pg_hba.conf` | Who may connect to the primary |
| `./replication/replica.sh` | Start script shared by both replicas |
| `./scripts/verify-replication.sh` | The checks listed above |
| `./storage/db/replica-intranet/` | The intranet replica's database files |
| `./storage/db/replica-offsite/` | The offsite replica's database files |

Stop the stack with `docker compose down` before copying or zipping `storage/`.

---

# Sprint 5 notes: Caddy proxy (unchanged below)

**Developer:** Ayoola Morakinyo

**Branch:** `sprint5-Ayoola`

**Base:** team `main` at `e0f3c52`

## What Sprint 5 adds

Caddy (https://caddyserver.com, open source, Apache 2.0) is now the only way into Clicker.
NocoBase no longer publishes a port. Public routes are open from anywhere. Admin routes,
meaning anything that changes how NocoBase is configured, only answer requests that come
from the intranet, including staff working from home over the WireGuard VPN.

| Network | Subnet | Who is on it |
| --- | --- | --- |
| `public` (internet and DMZ) | 10.0.1.0/24 | proxy 10.0.1.10, VPN server 10.0.1.20, home computer 10.0.1.30 |
| `intranet` (no route out) | 10.0.2.0/24 | proxy 10.0.2.10, VPN server 10.0.2.20, office computer 10.0.2.40, NocoBase, PostgreSQL |

This computer plays the public internet: **http://localhost:13005** reaches the proxy's
public side.

### Public and admin routes

The rule lives in `proxy/Caddyfile`.

| Admin only (intranet or VPN) | Public |
| --- | --- |
| Settings screens: `/admin/settings/*`, `/admin/pm/*`, `/admin/plugins/*` | Sign-in, the attendant and manager screens, and every other page |
| API actions that change plugins, collections, fields, page layouts and page models, routes, roles and permissions, users, workflows, authenticators, backups, API keys, environment variables or system settings, plus `app:restart` | All reads that pages need (`pm:listEnabled`, `roles:check`, `uiSchemas:getJsonSchema` and others), sign-in, and the Clicker data actions (entries, exits, events, venues) |

Blocked requests get **403** with the header `X-Clicker-Proxy: blocked`. The rule ignores
upper case, doubled slashes and an encoded colon (`%3A`). Caddy decides "intranet" by the
address actually connected to it (`remote_ip`), so a forged `X-Forwarded-For` header does
not help an outside request.

### Working from home

The `vpn` service is a WireGuard server (linuxserver/wireguard). On first start it creates
a profile for one peer, `home`, in `storage/vpn/server/peer_home/`. The profile only routes
the intranet (10.0.2.0/24) through the tunnel. Everything else stays on the home network.

The `home` service is a work-from-home computer on the internet with that profile
installed. Its browser sends admin requests to the proxy's intranet address,
**http://10.0.2.10**. They travel through the tunnel and arrive from the VPN server
(10.0.2.20), so Caddy allows them. The same admin page on the public address,
http://10.0.1.10, is blocked.

To use a real laptop instead: publish the VPN port by adding
`ports: ["51820:51820/udp"]` to `vpn`, set `SERVERURL` to the office's public address,
import `storage/vpn/server/peer_home/peer_home.conf` into the WireGuard app, and browse to
http://10.0.2.10/admin/settings.

## Run and verify

1. Start Docker Desktop.
2. In this folder run `docker compose up -d --wait --wait-timeout 600`.
3. Run `./scripts/verify-proxy.sh`. It checks the site from three places: this computer
   (outside), the office computer (intranet), and the home computer (over the VPN). It also
   turns the VPN off and on again to show that the tunnel is what grants access. All checks
   are read-only. Expected last line: `32 passed, 0 failed`.
4. Optional, by hand:
   - Open http://localhost:13005, sign in as `entry@clicker.test` / `admin123`, and record
     an entry. The public screens work.
   - Open http://localhost:13005/admin/settings. The proxy answers 403.
   - Start the home browser: `docker compose --profile browser up -d home-browser`, open
     http://localhost:7900 (password `secret`), start Chrome there, and open
     http://10.0.2.10/admin/settings. The settings page loads, through the VPN.
5. Optional: `cd tests && npm ci && CLICKER_TEST_URL=http://localhost:13005 npm test`
   runs the attendant and manager screen tests through the proxy from outside. They write
   prefixed test records, so use a disposable copy.

| Host path | Contents |
| --- | --- |
| `./proxy/Caddyfile` | The proxy rule |
| `./storage/proxy/` | Caddy data and config |
| `./storage/vpn/server/` | VPN server keys and the generated `home` profile |
| `./storage/vpn/home/` | The home computer's installed VPN profile |
| `./vpn/home-peer.sh` | Installs the generated profile on the home computer at startup |

---

# Sprint 4 notes: Selenium tests and usability plan

Written for `sprint4-Ayoola`. Since Sprint 5 the site is reached through the Caddy proxy, and
the Selenium tests reach it at the proxy's intranet address. The proxy networks use fixed
addresses, so stop the main stack (`docker compose down`) before an isolated test run.

Sprint 4 adds Selenium end-to-end testing and a six-task usability plan for the
existing Clicker entry, exit and manager screens. Individual user sessions and
the team discussion are being completed separately by Ayoola.

Current validation: a fresh isolated installation passed all eight tests on
October 25. The final ZIP must also pass a complete run after extraction; its
SHA256 checksum and verification report are supplied alongside the archive.
See [validation](docs/sprint4/validation.md) for the evidence and earlier failures.

## Start the website

Install and start Docker Desktop, or Docker Engine with Compose v2. Extract the
submission and open a terminal in the directory containing this README and
`compose.yml`, then run:

```sh
docker compose up -d --wait --wait-timeout 600
```

Open **http://localhost:13005** (through the Sprint 5 proxy). Use the repository root,
not the old `capstone/` subdirectory. First startup restores the seed, applies migrations,
and starts NocoBase; allow several minutes. If port 13005 is occupied, put
`CLICKER_PORT=13006` in a `.env` file beside Compose and use that port instead.

All demo passwords are **`admin123`**:

| Role | Email | Screen |
| --- | --- | --- |
| Entry attendant | `entry@clicker.test` | Entryway attendant |
| Exit attendant | `exit@clicker.test` | Exit attendant |
| Attendance manager | `manager@clicker.test` | Manager attendance |
| Administrator | `admin@nocobase.com` | All pages and configuration |

Use a new private browser window when changing roles during a participant
session. This branch tests the merged team implementation; the separate local
Sprint 3 session-lifecycle fixes were not silently brought into this branch.

Entry/exit attendants select an active event and a compatible station, then
record one person. The manager filters attendance by venue, status and event
name. The fictional Harbor Community Night starts at 412/500, Eastside Open
Gym at 267/800, and the closed Harbor Workshop at 420 entries, 420 exits and
zero inside. Entries can include repeat visits by the same person.

## Run the Selenium tests

The Compose **e2e** profile adds a real Chromium browser in the `selenium`
service and a Python/pytest runner in `e2e`. No host Python, browser driver or
Node.js installation is required for these tests. Initial setup downloads a
large browser image; allow time and disk space for it.

**Recommended: a fresh isolated test installation for each run.** On macOS,
Linux, WSL or Git Bash:

```sh
sh scripts/run-e2e.sh
```

This creates separate bind mounts under `.test-runs/<run-id>/`, uses port
13144, waits for app and browser health, runs all tests, saves results and
container logs, and takes down only its own containers. Existing demo data is
not changed. Set `E2E_PORT=13145` if the default test port is occupied.
The command exits nonzero for failed tests or startup failure.

**Portable direct commands** (also work in PowerShell) against this folder's
local demo:

```sh
docker compose --profile e2e up -d --wait --wait-timeout 600 proxy selenium
docker compose --profile e2e run --rm --build e2e
```

Direct runs create new synthetic venues, events and stations in this demo and
record attendance in those new scenarios. They do not reset the existing
Harbor or Eastside counts. Prefer the isolated command for repeated runs.

Run one task while diagnosing a failure:

```sh
docker compose --profile e2e run --rm e2e pytest -v -k t4 -p no:cacheprovider --junitxml=/artifacts/results.xml
```

Results appear in `test-results/` for direct runs, or the printed
`.test-runs/<run-id>/results/` directory for isolated runs:

- `results.xml`: JUnit report with pass/fail details.
- Failure `.png`, `.html` and `.json`: screenshot, rendered page and test error.
- `compose.log`: service logs retained by the isolated runner.

The suite performs **eight checks for six tasks**: T1 is parameterized for the
three staff accounts. It uses normal browser clicks/typing and explicit waits.
Fixture API calls create fictional preconditions and independently verify
saved counts; they do not perform the UI actions being assessed.

| Task | Coverage |
| --- | --- |
| T1 | Sign in to the assigned role's screen, for all 3 accounts |
| T2 | Select event/station, record one entry, verify counts and persistence |
| T3 | Record one exit, stop at zero, retain the result after reload |
| T4 | Fill the final space, explain full capacity, block further entry |
| T5 | Filter manager attendance, verify totals, recover from no results |
| T6 | Review a closed event's historical totals without changing them |

See [the usability plan](docs/sprint4/usability-plan.md) for participant prompts
and measurable success criteria. See [validation](docs/sprint4/validation.md)
for what has actually been executed; the presence of test code is not evidence
that it passed.

## Conduct the three individual user tests

Recruit at least three people outside the class. Follow
[the usability plan](docs/sprint4/usability-plan.md) and record every issue in
its **Observations** section. Before each participant, create fresh scenarios:

```sh
docker compose --profile e2e run --rm --build e2e python prepare_usability.py --participant P1
```

Use `--participant P2` and `--participant P3` for the other sessions. The
command creates independent scenarios, prints the event, venue and station
names, and writes both JSON setup data and a ready-to-use text observation
sheet to `test-results/`. Substitute these names in the task prompts. Keep observation notes anonymous and document actual behavior,
assistance and quotations. No participant observations are prefilled.

Use [the discussion preparation](docs/sprint4/team-discussion.md) after all
team members finish Deliverables 1 and 2. Start and verify Teams transcription,
compare findings, select 8–10 pressing items, and create their GitHub issues.
[Earlier feedback](docs/sprint4/feedback-and-next-steps.md) explains why startup
portability and meaningful recorded discussion are priorities.

## Data and packaging

| Host path | Container destination | Purpose |
| --- | --- | --- |
| `storage/` | `/app/nocobase/storage` | NocoBase runtime data and uploads |
| `storage/db/postgres/` | `/var/lib/postgresql/data` | Database records, users, roles and page models |
| `scripts/` and `seed/` files | Read-only startup file mounts | Migrations, seed database, logo |
| `tests/e2e/` | `/tests` | Selenium test source and fixture setup |
| `test-results/` | `/artifacts` | Test reports and failure evidence |

The browser itself needs no persistent bind-mounted data. Runtime directories
are ignored by Git but **must be included in the requested submission ZIP**.
The package script includes empty directories, which a partial database copy
can lose. Never delete `storage/` just to restart the application.

After testing, stop the services cleanly and package using host Python 3:

```sh
docker compose --profile e2e down
python3 scripts/package-sprint4.py
```

Output: `dist/Sprint4_Ayoola_Deliverable1.zip`. The packager refuses a running
bind mount in any running container, an incomplete database, or a missing
Selenium report. It includes Compose, README, bind mounts, startup files, test
source and supporting documentation, and writes a SHA256 checksum. It will not overwrite an
existing ZIP. Keep `.env` files, personal contact details and unrelated files
out of the submission.

To package a stopped isolated test run while keeping the participant website
running, use its printed paths:

```sh
python3 scripts/package-sprint4.py --storage .test-runs/<run-id>/storage --results .test-runs/<run-id>/results
```

Only the selected test storage must be stopped. Participant observations remain
in the separate participant installation and are not copied into this archive.

**Verify the exact ZIP before uploading:**

```sh
sh scripts/verify-sprint4-zip.sh dist/Sprint4_Ayoola_Deliverable1.zip
```

This extracts to a new directory, uses only the packaged bind mounts, creates
a fresh Selenium service, and writes a new report under
`.test-runs/zip-<run-id>/verification-results/`. It does not reuse the report
included in the ZIP or alter participant data. The printed `verification.json`
records the exact archive hash and outcome. Set `E2E_PORT=13146` if necessary.

Alternatively, extract it to a new directory,
create a `.env` there containing `CLICKER_PORT=13145`, and run:

```sh
docker compose -p clicker-s4-zip-check --profile e2e up -d --wait --wait-timeout 600 proxy selenium
docker compose -p clicker-s4-zip-check --profile e2e run --rm --build e2e
docker compose -p clicker-s4-zip-check --profile e2e down
```

Confirm startup, role sign-ins and all tests. The separate directory ensures
this checks the packaged bind mounts rather than reusing your working data.
The original ZIP remains unchanged by extraction testing. Upload the completed
usability plan separately for Deliverable 2 after actual sessions. The final
archive checksum and extraction verification are recorded alongside the ZIP.
The [verified requirements](docs/sprint4/requirements.md) cover the rubric and
remaining human evidence; [issue-template.md](docs/sprint4/issue-template.md)
follows the instructor-linked guidance.

## Troubleshooting and references

```sh
docker compose ps -a
docker compose logs --tail=80 postgres prototype-migrations app
docker compose --profile e2e logs --tail=80 selenium
```

If PostgreSQL reports “directory exists but is not empty,” preserve that folder
and inspect whether the extracted database is complete, including `PG_VERSION`
and its empty subdirectories. Validate a new extraction of the package; do not
remove a database containing observations. For a Git clone, a genuinely empty
storage directory initializes from `seed/prototype.sql`.

The implementation inherited from Sprint 3 is in `ui/` and
`scripts/migrate-sprint3.sql`; prior checks are in
[the Sprint 3 validation notes](docs/sprint3-validation.md).

- [Official Docker Selenium setup](https://github.com/SeleniumHQ/docker-selenium)
- [Selenium explicit waits](https://www.selenium.dev/documentation/webdriver/waits/)
