# Distributed Online Shopping Platform (SNA project)

**Team 23:** ZITOUNI Issam, LABRECHE Oussama
Module: Systems & Network Administration, M1 Networks & Embedded Systems, University of Algiers 1.

## Summary

A small online shop (register, log in, browse, cart, order) that keeps working when a server fails.
It runs on a **Red Hat Enterprise Linux 10** VM (SELinux Enforcing) with Docker Compose:
**nginx** serves the pages, **HAProxy** shares requests between two stateless **Django** app
servers and sends database traffic to a **MariaDB primary**, with a **replica** (GTID replication)
that takes over after a manual promotion. Four tests prove app failover (0 failed requests),
database failover, an even 50/50 load split, and consistent data after failover.

## How to run

On the RHEL VM (needs Docker Engine + Compose, git, curl, jq, envsubst):

```bash
git clone https://github.com/issamo98/sna-shop-equipe23.git ~/sna-shop
cd ~/sna-shop
cp .env.example .env          # then change the passwords
./scripts/reset_all.sh        # build + start everything from zero, run all checks (~2 min)
./tests/run_all.sh            # the 4 required tests A–D (~6 min), summary at the end
```

Then open http://localhost:8090 (shop) and http://localhost:8404 (HAProxy stats).
After a database failover, `./scripts/promote_db2.sh` makes db2 the primary.

## Documents

- [report/report.md](report/report.md): the project report (architecture, topology, components, tests, limits)
- [report/topology.mmd](report/topology.mmd): network topology (Mermaid), rendered as [report/topology.png](report/topology.png)
- [report/defence-qa.md](report/defence-qa.md): likely defence questions with answers
- [docs/demo-runbook.md](docs/demo-runbook.md): step-by-step live demonstration
- [lb/README.md](lb/README.md): HAProxy explained in one page
- [app/README.md](app/README.md), [db/README.md](db/README.md), [frontend/README.md](frontend/README.md): each tier in plain words
- `evidence/`: saved output of every check and test
