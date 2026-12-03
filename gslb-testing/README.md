# GSLB Failover Testing

These tests check how the F5 Global Server Load Balancer (GSLB) answers for the API gateway when the health check on Gold, Gold DR or both sites fails.

| Environment | GSLB name | Health check |
|---|---|---|
| dev | `ggw.dev.api.gov.bc.ca.glb.gov.bc.ca` | `https://ggw.dev.api.gov.bc.ca/health` |
| prod | `ggw.api.gov.bc.ca.glb.gov.bc.ca` | `https://ggw.api.gov.bc.ca/health` |

Test has a health-api (`ggw.test.api.gov.bc.ca`) but no GSLB name: `ggw.test.api.gov.bc.ca.glb.gov.bc.ca` is NXDOMAIN.

The GSLB answers with Gold (`142.34.229.4`) or Gold DR (`142.34.64.4`), with a 30s TTL. It runs the health check against each site's router. The `/health` path is served by the `bcgov-health-api-<env>-generic-api` deployment in `b8840c-tools`, so scaling that deployment to 0 makes the site look down to the GSLB.

| File | What it is |
|---|---|
| [`gslb-test.sh`](gslb-test.sh) | Step-by-step test script (Dec 2026) |
| [`runs/`](runs/) | Probe logs from the Dec 2026 run, one TSV per scenario |
| [`2021-10-gslb-test-suite.md`](2021-10-gslb-test-suite.md) | The original suite and its Oct 2021 results |

## Running `gslb-test.sh`

You need `dig`, `curl`, and `oc` logged in to Gold and Gold DR with access to `b8840c-tools`:

```bash
oc login https://api.gold.devops.gov.bc.ca:6443 --web
oc login https://api.golddr.devops.gov.bc.ca:6443 --web
```

- **Contexts:** the script finds the contexts those logins wrote by matching the API server URL, so it doesn't matter what the contexts are called. To pick specific ones, set `GOLD_CTX` and `GOLDDR_CTX`. `status` prints the contexts it used.
- **Environments:** only `ENV=dev` (the default) can be changed. With `ENV=prod`, the read-only commands (`status`, `probe`, `watch` and `agent-dns`) also work.

Run one step at a time and check the result before the next:

```bash
./gslb-test.sh status
./gslb-test.sh agents off            # AUTOMATION_ENABLED=false on both switchover agents
./gslb-test.sh scenario gold-down
./gslb-test.sh restore
./gslb-test.sh scenario dr-down
./gslb-test.sh restore
./gslb-test.sh scenario both-down
./gslb-test.sh restore
./gslb-test.sh agents on             # only after 90s of both sites UP and Gold-only answers
```

- **Safety:** `scenario` refuses to scale a health-api down while either switchover agent has automation on, because the agents would fail dev over.
- **Pushing to dev:** don't push to dev while a test is running. The deploy resets the health-api replicas and the agents' `AUTOMATION_ENABLED`.
- **Each probe:**
  - checks both sites' `/health` directly
  - queries both GSLB nameservers with recursion off: `k` = `glbl-k.gov.bc.ca` (142.34.229.245) and `c` = `glbl-c.gov.bc.ca` (142.34.94.245)
  - queries the tester's normal resolver (`sys`)
  - records the answer: `GOLD`, `DR`, `BOTH[order]`, `EMPTY`, `NXDOMAIN`, `SERVFAIL` or `TIMEOUT`, with the TTL
- **Watch length:** `restore` and `gold-down` stop watching once every resolver has shown the expected end state for 45s (`SETTLE`). `dr-down` (120s) and `both-down` (240s) always watch the full time.
- **Expected user impact:**
  - `gold-down`: clients of the GSLB hostnames go to DR.
  - `both-down`: those hostnames stop resolving.

## Results: 2026-12-03 (dev)

| Scenario | Oct 2021 | Dec 2026 |
|---|---|---|
| gold-down | DR only after 1–30s | DR only, ~50s after Gold `/health` failed. Both nameservers switched in the same probe. |
| restore after gold-down | Gold after 20–40s | Gold ~22s after scaling back up |
| dr-down | Gold only | Gold only, no change |
| both-down | Empty answer, or both IPs, alternating query by query, after 30–45s | **No answer**: the nameservers drop A queries for the name, ~55s after both `/health` failed. Recursive resolvers return SERVFAIL. |
| restore after both-down | — | Gold ~35s after scaling back up (~3s after `/health` was UP). Nothing cached the failure. |

### Details

**gold-down** ([log](runs/20261203T191251Z-dev-gold-down.tsv), [restore](runs/20261203T191614Z-dev-happy.tsv))
- Gold's health-api was scaled to 0 at 19:12:52Z, and `/health` failed at 19:13:10Z.
- `glbl-k` and `glbl-c` both answered DR only from 19:14:00Z.
- For about 30s after the switch, the normal resolver alternated between Gold and DR as cached answers expired.
- The switchover agents (cluster DNS) saw DR 26–32s after the GSLB did.

**dr-down** ([log](runs/20261203T192317Z-dev-dr-down.tsv), [restore](runs/20261203T192525Z-dev-happy.tsv))
- Both nameservers answered Gold only for the whole 2 minutes.
- One `sys` timeout at +66s came from the tester's own network; `k` and `c` answered on that probe.

**both-down** ([log](runs/20261203T192726Z-dev-both-down.tsv), [restore](runs/20261203T193158Z-dev-happy.tsv))
- Both `/health` checks failed at 19:27:47Z.
- From about 19:28:42Z, every A query for `ggw.dev.api.gov.bc.ca.glb.gov.bc.ca` to either nameserver timed out.
- During the outage the same nameservers still answered:
  - AAAA queries for the dev name (NOERROR, no records)
  - the `glb.gov.bc.ca` SOA
  - the prod name `ggw.api.gov.bc.ca.glb.gov.bc.ca`
- A public recursive resolver returned SERVFAIL.
- Both switchover agents logged `No DNS response` until the restore.
- This differs from Oct 2021, when the answers were empty, or alternated between empty and both IPs. The GSLB configuration has probably changed since then.

### What this means

- **Detection time:** a site whose health check fails is taken out of DNS about 50s later. Clients and the switchover agents then wait up to one more TTL (30s) for cached answers to expire.
- **"No answer" means no healthy site:** when one site fails, the GSLB answers with the other site's IP. It gives no answer only when no site is healthy, so a sustained "no answer" means both health checks are failing (or a resolver problem), not a single-site failure.
- **Client experience when both sites are down:** clients get slow failures (resolver timeouts or SERVFAIL), not a quick NXDOMAIN. Recovery takes about 30s once either site is healthy again.

### Log format

Each `runs/*.tsv` has one row per probe:

```
time_utc  elapsed_s  gold_health  dr_health  k  k_ttl  c  c_ttl  sys  sys_ttl
```

Lines starting with `#` mark events: the scenario start, each scaling step, and an early stop.
