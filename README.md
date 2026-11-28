# bitsql

A memory-only SQL Server emulator written in [MoonBit](https://www.moonbitlang.com).
Real `tedious` / `mssql` clients connect to it over TDS, so test suites can drop
the ~1.6 GB `mssql/server` container in favor of a 35 MB image that starts in
about 0.13 s and idles at about 5 MB of RAM ([benchmarks](#benchmarks)).

Ready to try in application CI as a lightweight replacement for the SQL Server
2025 container. [Try SQL in your browser](https://mirek.github.io/bitsql/) or
follow the container swap below. See [SQL Server 2025 coverage](#sql-server-2025-coverage)
for the release boundary and [the roadmap](docs/design/roadmap.md) for ongoing work.

Behavior is checked against captures from real SQL Server. A feature the
emulator doesn't support fails with an `Emulator: …` error (numbers
50100–50199) instead of returning a guess. The deliberate exception is
[Query Store and diagnostic history](docs/design/query-store.md) record native
statement executions and index usage. Optional
[query diagnostics](docs/design/query-diagnostics.md) inspect execution on demand.

Some core arithmetic is formally verified, not only tested: on every gate run
`moon prove` checks with SMT solvers that the TDS packet reader's bounds check
never overflows or accepts a truncated packet, that date ↔ day-number
conversion stays inside 0001–9999, that `datetime2`/`time` scale rounding is
exact half-up and never leaves the day, and that legacy `datetime` 1/300 s
rounding round-trips and carries midnight into the next day. Writing these
specs exposed two bugs, both fixed: a packet that could crash the server and a
`GETDATE()` that could return 24:00. See
[formal proofs](docs/design/verification.md#formal-proofs-moon-prove).

```bash
docker run --rm -p 1433:1433 mirek/bitsql --auto-create-databases
```

Docker tags `0.1.34`, `0.1` and `latest` include native Linux amd64 and arm64 images.
`SELECT @@VERSION` returns `mirek/bitsql@X.Y.Z`, so you can tell which release
you're connected to, and the image has `org.opencontainers.image.version` and
`revision` labels.

## Drop-in replacement for `mcr.microsoft.com/mssql/server`

Change the image name. Connection settings stay the same:

- **Credentials:** any user name and password are accepted, so the existing
  `sa` / `MSSQL_SA_PASSWORD` values keep working. `ACCEPT_EULA`,
  `MSSQL_SA_PASSWORD`, `MSSQL_PID` and other `MSSQL_*` variables are ignored.
- **Port:** 1433 inside the container.
- **TLS:** works with tedious / mssql defaults (`encrypt: true` plus
  `trustServerCertificate: true`, as for SQL Server's self-signed
  certificate), and with `encrypt: false`. Prisma URLs work with
  `encrypt=true` or `encrypt=false`. The built-in certificate's private key
  is public (it's in the source), so the default TLS protects nothing. It is
  for tests only. Pass `--tls-cert`/`--tls-key` for anything else.
- **Databases:** `master`, `tempdb`, `model` and `msdb` exist at start.
  `CREATE DATABASE` works. If the tests connect straight to a database that
  nothing creates, start the server with `--database NAME` (repeatable) or
  `--auto-create-databases`. Otherwise the login fails with error 4060, as it
  does on SQL Server.
- **Memory only:** all data is lost when the container stops, so volumes
  under `/var/opt/mssql` have no effect and can be removed.
- **Health checks:** the image is minimal and hardened, so it has no shell
  and no `sqlcmd`. Replace `sqlcmd` health checks with a TCP or login probe. Since
  the server is ready about 0.1 s after start, most suites can drop the wait
  entirely.

docker compose:

```yaml
services:
  db:
    image: mirek/bitsql:0.1              # was mcr.microsoft.com/mssql/server:2025-latest
    command: ["--auto-create-databases"]
    ports: ["1433:1433"]
    environment:                         # optional; kept for SQL Server parity, ignored
      ACCEPT_EULA: "Y"
      MSSQL_SA_PASSWORD: "Your_password123"
```

GitHub Actions: `services:` can't pass server arguments. Either create the
database in test setup, or start the container in a step:

```yaml
steps:
  - run: docker run -d --name db -p 1433:1433 mirek/bitsql:0.1 --database app
  - run: npm test   # Server=localhost,1433; Database=app; User Id=sa; Password=anything
```

Testcontainers (Node). The `MSSQLServerContainer` module waits for SQL
Server's log lines, so use a generic container:

```js
import { GenericContainer, Wait } from 'testcontainers'

const db = await new GenericContainer('mirek/bitsql:0.1')
  .withCommand(['--auto-create-databases'])
  .withExposedPorts(1433)
  .withWaitStrategy(Wait.forListeningPorts())
  .start()
const config = {
  server: db.getHost(),
  authentication: { type: 'default', options: { userName: 'sa', password: 'x' } },
  options: { port: db.getMappedPort(1433), database: 'app', trustServerCertificate: true },
}
```

For fast test isolation, seed once, run `EXEC emulator.snapshot 'seed'`, then
run `EXEC emulator.restore 'seed'` before each test.

Clients checked by the harness: tedious and mssql (Node), plus knex,
Sequelize, TypeORM and Prisma through `harness/orm`.

Server options (append them after the image name): `--version`, `--listen HOST:PORT`, `--database NAME`
(repeatable), `--auto-create-databases`, `--tls-cert FILE --tls-key FILE`
(PEM; default a built-in self-signed localhost certificate), `--no-tls`,
`--http-ca FILE` (PEM trust roots for outbound HTTPS; default system roots),
`--max-request-work N` (runaway-request budget; a request past it fails with
Emulator error 50108), `--record FILE` (event log for `replay`), `--spin-us N`
(after a request, poll N µs for the next one before sleeping, as SQL Server's
schedulers do: lower latency for back-to-back requests at the cost of CPU
while they run; default 100, `0` sleeps at once).

## Node tests without Docker (npm)

The `bitsql` npm package runs the same engine compiled to WebAssembly, with
a thin TypeScript host for sockets, TLS and timers. It starts from test setup
on any OS with Node 22+, with TypeScript typings included. There's no
container, no native binary and no EULA:

```bash
npm install --save-dev bitsql
```

```ts
import { start, type BitsqlServer } from "bitsql"
import { Connection } from "tedious"

let server: BitsqlServer
beforeAll(async () => { server = await start({ databases: ["app"] }) })
afterAll(() => server.stop())

test("query", () => {
  const connection = new Connection(server.tedious("app")) // or server.mssql("app"), server.connectionString("app")
  // …
})
```

Each `start()` runs its own server in a worker thread on a free port, so
parallel Jest workers never share data, and a forgotten `stop()` doesn't
keep the runner alive. Startup takes about 0.1 s. Queries run about 1.5–2.5×
slower than the native image, which is still fast for tests. Every release
passes the same client suite as the image. Options and a Jest `globalSetup`
example: [npm/bitsql/README.md](npm/bitsql/README.md).

## Row ordering compatibility

Queries without `ORDER BY` can return a different row order from SQL Server.
In particular, bitsql scans can retain insertion order where SQL Server chooses
an ordered clustered or covering unique-index scan. Add `ORDER BY` on the
required keys to table listings and other order-sensitive queries.

`MERGE` can also expose a different order through a trigger's `inserted` table,
changing identity assignment in an audit table. Compare audit events by business
keys and contents, rather than assuming identity order follows the source rows.
Captured examples and the SQL Server version differences are recorded in
[the compatibility findings](docs/reference/compatibility-2026-10-05.md).

## SQL Server 2025 coverage

bitsql targets SQL Server 2025 (17.x), using oracle
captures from 17.0.5005.3. Coverage is aimed at application CI: tested SQL,
metadata, TDS and ORM behavior. It does not imply complete server equivalence.
See the [feature audit](docs/design/sql2025-audit.md) and
[deferred work](docs/design/sql2025-future-work.md) for the release boundary.
Operational backup/replica features, optimizer internals and advanced inference
concurrency remain outside this release. Concurrent table changes during an
embedding HTTP wait raise an explicit unsupported error.

Native execution history now populates Query Store under `QUERY_CAPTURE_MODE=ALL`,
with real counts, host-measured durations/CPU, numeric modeled logical reads,
zero physical reads, linked runtime intervals and
flush/clear/reset/remove behavior. Diagnostic views expose query and index usage,
partition statistics, host facts and scoped missing-index advice. Monitoring is
not complete SQL Server equivalence: AUTO/CUSTOM admission, nested statement
profiling, Showplan, forcing, retention quotas and SQL Server resource accounting
remain outside this implementation. See the [supported boundary](docs/design/query-store.md).

## Query diagnostics

Inspect bitsql's logical plan without executing, or execute once with counters:

```sql
EXEC emulator.explain @sql = N'SELECT id FROM orders WHERE id = 42';
EXEC emulator.profile @sql = N'SELECT TOP 10 id FROM orders ORDER BY total DESC';
```

Explain returns `plan_text` and versioned `report_json`. Profile first returns the
query's ordinary result, then the same report with storage access counters,
returned rows, work units and observed join/sort/Top-N choices. Collection is
**off by default**: only `emulator.profile` instruments execution, and it retains
no history. These are bitsql plans, not SQL Server cost estimates or Showplan.
See [usage, counter definitions and limitations](docs/design/query-diagnostics.md).

## Benchmarks

We measured the profile-guided 0.1.34 amd64 image against SQL Server 2025
Developer Edition on November 28, 2026. Both ran on the same Ryzen 9 7950X3D
host with Docker 29.1.3 and tedious over loopback with TLS. Cold start is the
median of three starts per image. The client timings use the native build from linux.local.
Compressed download sizes come from the published amd64 manifests.

|  | bitsql | SQL Server | % of SQL Server | Factor |
| --- | ---: | ---: | ---: | ---: |
| Image download (compressed) | 12.7 MiB | 454.1 MiB | 2.8% | 36× better |
| Image size on disk | 32.0 MiB | 1.59 GiB | 2.0% | 51× better |
| Cold start: `docker run` → first query (median) | 101 ms | 2.59 s | 3.9% | 26× better |
| CPU time until ready | 20.7 ms | 2.93 s | 0.7% | 142× better |
| Memory idle after start | 3.8 MiB | 1.17 GiB | 0.3% | 317× better |
| Memory after workload | 46.3 MiB | 1.21 GiB | 3.7% | 27× better |
| Memory peak (incl. page cache) | 46.4 MiB | 1.24 GiB | 3.7% | 27× better |
| Login (new connection, TLS, median) | 2.10 ms | 42.5 ms | 4.9% | 20× better |
| `SELECT 1` round trip (median) | 0.09 ms | 0.15 ms | 57% | 1.8× better |
| Drop + create 2-table schema (median) | 0.12 ms | 6.53 ms | 1.8% | 55× better |
| 1000 parameterized INSERTs | 132 ms | 943 ms | 14% | 7.2× better |
| 1000 parameterized point SELECTs (median of 5) | 111 ms | 123 ms | 90% | 1.1× better |
| 200 transactions (INSERT + UPDATE) | 36.6 ms | 228 ms | 16% | 6.2× better |
| Join + GROUP BY report (median) | 0.66 ms | 0.94 ms | 70% | 1.4× better |
| Load 20000 + 20000 rows (GENERATE_SERIES) | 33.4 ms | 56.2 ms | 59% | 1.7× better |
| 24 query/DML shapes over 20000 rows (total) | 208 ms | 726 ms | 29% | 3.5× better |

| Shape (20000 rows) | bitsql | SQL Server | % of SQL Server | Factor |
| --- | ---: | ---: | ---: | ---: |
| GROUP BY p (997 groups) | 1.04 ms | 2.91 ms | 36% | 2.8× better |
| GROUP BY v (5003 groups) | 3.66 ms | 5.24 ms | 70% | 1.4× better |
| SELECT DISTINCT v | 3.18 ms | 4.79 ms | 66% | 1.5× better |
| COUNT(DISTINCT v) | 2.33 ms | 4.16 ms | 56% | 1.8× better |
| UNION | 5.44 ms | 8.26 ms | 66% | 1.5× better |
| EXCEPT | 5.53 ms | 7.40 ms | 75% | 1.3× better |
| INTERSECT | 2.38 ms | 4.29 ms | 55% | 1.8× better |
| IN (uncorrelated subquery) | 2.98 ms | 6.17 ms | 48% | 2.1× better |
| NOT IN (uncorrelated subquery) | 1.98 ms | 3.21 ms | 62% | 1.6× better |
| EXISTS (correlated, unindexed) | 4.09 ms | 6.18 ms | 66% | 1.5× better |
| scalar subquery (correlated) | 2.97 ms | 6.04 ms | 49% | 2.0× better |
| scalar subquery (uncorrelated) | 3.84 ms | 4.64 ms | 83% | 1.2× better |
| equi-join | 1.27 ms | 6.36 ms | 20% | 5.0× better |
| ORDER BY v | 1.59 ms | 2.68 ms | 59% | 1.7× better |
| ORDER BY v after a shared non-ASCII prefix | 2.20 ms | 3.11 ms | 71% | 1.4× better |
| ORDER BY accented text | 2.21 ms | 3.29 ms | 67% | 1.5× better |
| ROW_NUMBER over v | 3.95 ms | 7.12 ms | 55% | 1.8× better |
| DELETE WHERE IN (subquery) | 11.1 ms | 107 ms | 10% | 9.6× better |
| UPDATE FROM join | 18.8 ms | 38.1 ms | 49% | 2.0× better |
| UPDATE all rows | 16.9 ms | 35.3 ms | 48% | 2.1× better |
| INSERT with FOREIGN KEY | 20.1 ms | 45.7 ms | 44% | 2.3× better |
| DELETE parent rows (FK checked) | 26.4 ms | 129 ms | 21% | 4.9× better |
| DELETE with ON DELETE CASCADE | 44.8 ms | 247 ms | 18% | 5.5× better |
| MERGE | 19.1 ms | 38.4 ms | 50% | 2.0× better |

Query/DML shapes: median of 5 timed runs after one warm-up; total is the sum of those medians.

images: bitsql=mirek/bitsql:0.1.34-amd64, mssql=mcr.microsoft.com/mssql/server:2025-latest@sha256:05644dad1266ca3d445d1e8f6d2ebb9a6a03df9a39376e0f7b48917356dca9d9
Point SELECTs: median of five 1000-query batches after one full warm-up batch; all executions check SQL errors.

The 24 query and DML shapes took 208 ms in total on bitsql and 726 ms on
SQL Server. The closest timing was 1,000 parameterized point reads at 111 ms
and 123 ms. See the [methodology](docs/design/performance.md) and
[raw samples](website/public/benchmark-0.1.34.json).

To reproduce (pulls both images; uses containers `bitsql-bench-*` on ports
47340/47341 and removes them afterwards):

```bash
cd harness && npm install
npm run bench:compare                            # prints these tables
npm run bench:compare -- --starts 5 --json out/bench-compare.json
npm run bench:compare -- --from out/bench-compare.json   # re-render tables only
BITSQL_IMAGE=bitsql:dev npm run bench:compare -- --only bitsql
```

## Website and browser playground

The [website](https://mirek.github.io/bitsql/) includes measured comparisons,
a container migration guide, and the actual SQL engine running locally in a
browser Web Worker. The site lives in [`website/`](website/README.md), uses
TypeScript and pnpm, and is published to GitHub Pages by the Pages workflow.

## Building

```bash
moon build --target native --release
docker build -t bitsql .
docker run -p 1433:1433 bitsql --database app
```

Build, test and publish the native host architecture with
`scripts/docker-publish.sh --push`. The npm package (WebAssembly, any
platform) is built, run through the harness and published with
`scripts/npm-publish.sh --push` (after `npm login`).

- Design: [docs/design/](docs/design/README.md)
- Contributing and agent guide: [CLAUDE.md](CLAUDE.md)

## License

Public domain, [CC0 1.0](LICENSE.md); see [AUTHORS.md](AUTHORS.md).
Contributions are accepted only under the same dedication: add your name to
AUTHORS.md in your first contribution. Third-party parts (the MoonBit standard
library and `moonbitlang/async` compiled into the binary, the RE2 Unicode
tables, the vendored MoonBit docs) keep their own licenses; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

Microsoft and SQL Server are trademarks of the Microsoft group of companies.
bitsql is an independent project. It is not affiliated with, endorsed by or
sponsored by Microsoft.
