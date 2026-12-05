# Clicker Sprint 6: PostgreSQL streaming replication

**Developer:** Amninder Sandhu  |  **Branch:** `sprint6-Amninder`  |  **Database:** PostgreSQL 16 streaming replication

Sprint 6 Deliverable 1 copies the website's PostgreSQL database to two **standby** servers
that follow the primary by streaming its write-ahead log (WAL):

* **`replica-intranet`**, a standby inside the office intranet.
* **`replica-offsite`**, a standby on an "offsite" (work-from-home) network. It can only reach
  the primary through a **WireGuard VPN**, so all of its replication traffic goes through the tunnel.

NocoBase keeps reading and writing the primary (`postgres`). The standbys are read-only copies.

## How it is laid out

```
        INTRANET 10.78.2.0/24                                  OFFSITE 10.78.1.0/24
  +----------------------------------------------+      +------------------------------+
  |  NocoBase (app)                              |      |                              |
  |       |                                      |      |   wfh-vpn   (10.78.1.30)     |
  |       v                                      |      |      |  shares its network   |
  |  postgres PRIMARY  10.78.2.11  ----WAL---->  replica-intranet 10.78.2.12            |
  |       ^                                      |      |      v                       |
  |       | port 5432                            |      |   replica-offsite            |
  |  vpn-server (10.78.2.20) <==== WireGuard tunnel 10.78.9.0/24 =====> wfh-vpn         |
  |       (also 10.78.1.20 on the offsite side)  |      |                              |
  +----------------------------------------------+      +------------------------------+
```

* **`postgres`** is the primary. It now allows replication connections and keeps a *replication slot*
  for each standby, so a standby that is offline for a while can catch up later.
* **`replica-intranet`** copies the primary with `pg_basebackup` on its first start, then streams the WAL
  directly over the intranet network.
* **`vpn-server`** is a WireGuard gateway on the intranet. Inside the tunnel it listens on `10.78.9.1:5432`
  and hands those connections to the primary.
* **`wfh-vpn`** is the offsite end of the tunnel. **`replica-offsite`** has no network of its own: it runs
  inside `wfh-vpn`'s network, so the only way it can reach the primary is `10.78.9.1:5432`, through the VPN.
* The primary sees the offsite standby arrive from the gateway (`10.78.2.20`). `postgres/pg_hba.conf` lets
  that address stream the WAL but rejects normal queries from it.

## Run it

1. Start Docker Desktop (or Docker Engine with Compose v2).
2. Extract the ZIP and keep all its folders together (`compose.yml`, `postgres/`, `replica/`, `vpn/`,
   `scripts/`, `seed/`, `storage/`).
3. Open a terminal in the folder that holds `compose.yml`.
4. Run: `docker compose up -d --build --wait --wait-timeout 900`

   The first start builds the small VPN helper image, restores the database, and then copies it to both
   standbys. It can take several minutes. When the command returns, every service is healthy.
5. NocoBase still works at **http://localhost:13003** (same demo accounts as below).

If port 13003 is busy, put `NOCOBASE_PORT=13004` in a `.env` file next to `compose.yml`.

## Verify it

**Automatic check.** Run it from the same folder:

```bash
bash scripts/verify-replication.sh
```

It ends with `Result: 13 passed, 0 failed`. It checks that the primary is read/write and both
replicas are standbys, that the primary shows both standbys as `streaming`, that the offsite replica connects to the
VPN address and the WireGuard handshake happened, that the offsite network cannot reach the primary
directly, that a row written on the primary appears on both replicas, that the replicas refuse writes,
and that all three have the same tables. It adds one small table, `replication_check`; nothing the website uses
changes.

**The same checks by hand:**

```bash
# 1. The primary lists both standbys. Expect two rows, both "streaming":
#    replica_intranet from 10.78.2.12 and replica_offsite from 10.78.2.20 (the VPN gateway).
docker compose exec postgres psql -U nocobase -d nocobase -c "select application_name, client_addr, state, sync_state from pg_stat_replication;"

# 2. Primary says f (false), both standbys say t (true).
docker compose exec postgres         psql -U nocobase -d nocobase -tAc "select pg_is_in_recovery();"
docker compose exec replica-intranet psql -U nocobase -d nocobase -tAc "select pg_is_in_recovery();"
docker compose exec replica-offsite  psql -U nocobase -d nocobase -tAc "select pg_is_in_recovery();"

# 3. Write on the primary...
docker compose exec postgres psql -U nocobase -d nocobase -c "create table if not exists replication_check(id serial primary key, note text); insert into replication_check(note) values ('hello from the primary');"

# ...and read it on both replicas (give it a second):
docker compose exec replica-intranet psql -U nocobase -d nocobase -c "select * from replication_check;"
docker compose exec replica-offsite  psql -U nocobase -d nocobase -c "select * from replication_check;"

# 4. A replica refuses writes ("cannot execute INSERT in a read-only transaction"):
docker compose exec replica-offsite psql -U nocobase -d nocobase -c "insert into replication_check(note) values ('nope');"

# 5. The offsite replica streams from the VPN address 10.78.9.1, and the tunnel has a handshake:
docker compose exec replica-offsite psql -U nocobase -d nocobase -c "select status, sender_host, sender_port from pg_stat_wal_receiver;"
docker compose exec wfh-vpn wg show wg0
```

**Prove the VPN carries the offsite replication.** This stops the VPN gateway, then starts it again.

```bash
bash scripts/verify-replication.sh --vpn-test
```

With the VPN down, the primary streams only to the intranet replica, the intranet replica still receives
new writes, and the offsite replica does not. When the VPN returns, the offsite replica catches up on its own
(it can take up to about a minute). The result is `Result: 17 passed, 0 failed`.

Watch the replicas work: `docker compose logs replica-intranet replica-offsite vpn-server wfh-vpn`.

## Files added in Sprint 6

| Path | What it is |
| --- | --- |
| `compose.yml` | Adds `replica-intranet`, `replica-offsite`, `vpn-server`, `wfh-vpn`, the `intranet` and `offsite` networks, and the replication settings on `postgres` |
| `postgres/pg_hba.conf` | Who may connect to the primary: the two standbys for replication only, the VPN gateway may not run queries, the intranet logs in with a password |
| `scripts/migrate-sprint6.sql` | Runs on every start: creates the `replicator` login and the two replication slots if they are missing |
| `replica/start-replica.sh` | Takes the base backup on a replica's first start (`pg_basebackup -R`), then starts it as a standby |
| `vpn/` | WireGuard helper image, the script that brings up each end of the tunnel, and the tunnel settings |
| `scripts/verify-replication.sh` | The automatic checks above |

The WireGuard keys in `vpn/` and the `replicator` password are demo values made for this project only.
Do not reuse them anywhere.

## Where the data lives

| Host path | Service | Contents |
| --- | --- | --- |
| `./storage/db/postgres` | primary (`postgres`) | The website's database |
| `./storage/db/replica-intranet` | `replica-intranet` | Copy of the database, filled by `pg_basebackup` on first start |
| `./storage/db/replica-offsite` | `replica-offsite` | Copy of the database, filled by `pg_basebackup` on first start |
| `./storage` (rest) | NocoBase | Runtime files and uploads |

The ZIP holds the three database folders **empty**. The primary restores `seed/prototype.sql` on its first
start, and each replica then copies the primary, so a clean `docker compose up` rebuilds everything.
Keep the three database folders together: if you reset one, reset all three (stop with `docker compose down`,
then empty `storage/db/postgres`, `storage/db/replica-intranet` and `storage/db/replica-offsite`). A replica
that was copied from an older primary will not follow a new one.

## Troubleshooting

* **`wg0` fails with "Protocol not supported" or "Unknown device type"**: the Docker host's Linux kernel has
  no WireGuard. Docker Desktop on Windows needs a recent WSL kernel (`wsl --update`, then restart Docker
  Desktop). On Linux, `sudo modprobe wireguard`.
* **A replica keeps printing "waiting for the primary" or "base backup failed"**: check
  `docker compose logs postgres prototype-migrations replica-offsite vpn-server wfh-vpn`. The offsite replica
  waits for the VPN, and both replicas wait for `prototype-migrations` to create the replication login.
* **A replica is unhealthy after you reset the primary only**: see "Where the data lives" and empty all three
  database folders.
* **"Pool overlaps with other one"**: another Docker network already uses `10.78.0.0/16`. Change the
  `10.78.x.x` addresses consistently in `compose.yml`, `postgres/pg_hba.conf`, `vpn/` and
  `scripts/verify-replication.sh`.
* **Git Bash on Windows**: run the commands exactly as written. They have no leading `/` paths, so Git Bash
  does not rewrite them.

Replication here is asynchronous: a standby can lag the primary by a moment, and nothing promotes a standby
automatically if the primary fails.

---

# Earlier work: Clicker Sprint 3

**Developer:** Ayoola Morakinyo

**Branch:** `sprint3-Ayoola`

**Base:** team `main` at `7f7bd2b74c7a75226137a9ac9c072961f2807956`

Sprint 3 Deliverable 1 adds separate NocoBase screens for entryway attendants,
exit attendants, and attendance managers. The original Sprint 2 collections and
administrator pages remain available.

## Start the website

1. Start Docker Desktop (or Docker Engine with Compose v2 on Linux).
2. Extract the ZIP. Keep all its directories together.
3. Open a terminal in the folder containing this README and `compose.yml`.
4. Run `docker compose up -d --wait --wait-timeout 600`.
5. Open **http://localhost:13003**. The first startup may take several minutes. Since Sprint 6 the database also has two replicas; see the top of this README.

No local Node.js, Python, PostgreSQL or NocoBase installation is needed to run
the submission. Start from the repository root, not the legacy `capstone/`
subdirectory. If the port is occupied, put `NOCOBASE_PORT=13004` in a `.env`
file next to Compose, start again, and open http://localhost:13004.

## Demo accounts

All accounts use the course-demo password **`admin123`**.

| Account | Email | Access |
| --- | --- | --- |
| Entryway attendant | `entry@clicker.test` | Entry screen and recording entries |
| Exit attendant | `exit@clicker.test` | Exit screen and recording exits |
| Attendance manager | `manager@clicker.test` | Read-only manager screen |
| Administrator | `admin@nocobase.com` | All screens and original administration pages |

Sign out before changing accounts, or use separate browser profiles. An
administrator may need to select the **Root** role to see all pages. These are
shared demo accounts; the web port is bound to the local computer only.

## Wireframes and matching screens

Open **`docs/wireframes/Sprint3_Ayoola_Wireframes.pdf`**. Its three pages were
created before implementing the GUIs and specify each role's layout, controls,
and feedback.
The assignment allows a tool like Visio rather than requiring a Visio file.

The GUIs are native NocoBase **JS blocks**, stored in the page model data. Their
reviewable JavaScript source files are in `ui/`.

### Entryway attendant

Sign in as `entry@clicker.test`. Choose **Harbor Community Night - Harbor
Center**, select **North Gate**, and click **+ Record one entry** once per person.
The event attendance and venue occupancy increase together. A success message
confirms the count. The screen also shows capacity, spaces remaining and recent
entries. Entry is rejected when the venue is full or closed.

### Exit attendant

Sign in as `exit@clicker.test`. Select the same event and **South Exit**, then
click **- Record one exit**. Attendance decreases, and an exit is rejected at
zero. Each screen requires an active event and an active station in the correct
venue and direction. **East Lobby** supports both directions for Eastside Open
Gym. The inactive Service Gate is not offered.

Both screens refresh every five seconds and provide manual refresh. Buttons
are disabled while saving. After an uncertain network response, **Retry last
entry/exit** reuses the request ID and cannot count twice. Keep the page open
until the uncertain count is resolved; a reload does not retain that retry.

### Manager attendance

Sign in as `manager@clicker.test`. Filter by venue, active/closed status or event
name. Summary totals reflect the filtered events. Each row shows its event,
venue, start time, status, entries, exits, people inside, and venue capacity.
Closed events retain historical totals. Entries include re-entry and are not a
count of unique people. Managers cannot edit attendance totals.

The deliverable supplies three example events. An administrator can configure
more events using NocoBase's collection/page configuration.

## Sample data

The active events carry forward the team's Sprint 2 opening balances: Harbor
Center has **412 of 500** occupants and Eastside Fieldhouse has **267 of 800**.
These opening balances are not newly generated click records. A closed **Harbor
Workshop** demonstrates history with 420 entries, 420 exits and zero inside.
All records represent fictional demo data.

New actions are stored in `entryRecords` and `exitRecords`. The original
`clickEvents` hardware-event prototype remains separate; it is not another
source of Sprint 3 attendance totals.

## Implementation

NocoBase provides authentication, roles, collections, API requests and native
page blocks. There is no separate website or external API service.

Each count inserts an immutable record and updates the event and venue in one
PostgreSQL transaction. Row locks serialize concurrent counts. Database checks
reject duplicate request IDs, invalid stations, closed events, entry beyond
capacity and exits below zero. Staff cannot directly edit totals or records.

NocoBase workflows were considered. A database trigger handles counting so
capacity validation and both total updates are atomic, even when different
attendants click at once. No manual workflow activation is needed.

## Persistence and submission contents

The ZIP contains **compose.yml, README.md, the complete storage bind mount,
wireframes, UI source, migrations and seed files**. The latter files are included
because Compose references them. The application and database were stopped
before the raw database files were copied into the archive.

| Host path | Container path | Contents |
| --- | --- | --- |
| `./storage` | `/app/nocobase/storage` | Runtime files and uploads |
| `./storage/db/postgres` | `/var/lib/postgresql/data` | Records, users, roles and page layouts |
| `./storage/db/replica-intranet`, `./storage/db/replica-offsite` | `/var/lib/postgresql/data` in the replicas | Copies of the database (Sprint 6) |
| `./postgres`, `./replica`, `./vpn` | Read-only mounts | Primary access rules, replica start script, WireGuard settings (Sprint 6) |
| Individual `./scripts` and `./seed` files | Read-only startup mounts | Migrations, initial database and logo |

For a fresh Git clone without `storage/`, startup restores the team seed and
applies the Sprint 3 migration. Repeated startup preserves records and passwords.
Do not delete `storage/` to restart the site.

```bash
docker compose down
docker compose up -d --wait --wait-timeout 600
```

To make a logical backup:

```bash
docker compose exec -T postgres pg_dump -U nocobase -d nocobase --no-owner --no-acl > backup.sql
```

Keep backups outside Git. Stop services before copying raw storage directories.
The original ERD and network PNGs are the team's Sprint 2 references; the team
report and updated network diagram belong to Deliverable 3.

## Troubleshooting and verification

```bash
docker compose ps -a
docker compose logs --tail=80 postgres prototype-migrations app
```

Wait for the app health check before signing in. A maintenance page during
startup is normal. If an administrator changed a password, use that password;
startup does not reset it.

See `docs/sprint3-validation.md` for completed checks. The optional integration
test `python3 scripts/test-sprint3.py` writes prefixed test records. Run it against
a disposable copy, not an installation with real counts. To rebuild page
configuration after editing `ui/`, run `python3 scripts/build-sprint3.py`, stop
the app, and start Compose again. No source rebuild is needed to use the ZIP.
