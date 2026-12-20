# Operations layer — runbook

Six agents watch the grocery price pipeline from inside Snowflake. This file
is the operating manual: who owns it, what each agent checks, how severities
are decided, what the agents may and may not do, how to change a threshold or
a model, and what to do when something fires. Design and controls:
[the plan](../../.claude/plans/shimmying-herding-flamingo.md) and
[ARCHITECTURE.md](../ARCHITECTURE.md).

**Owner / on-call:** the project owner (one person). Response target for a
CRIT: one business day. Escalation path: Proton email → GitHub issue in this
repo. Alerts and reports go to the owner's email (`alert_email` in `GROCERY_OPS.OPS_SETTING`) only.

## The one principle

**Sensors decide, agents explain, humans act.** Every severity comes from a
SQL view in `GROCERY_OPS` with thresholds in `OPS_CHECK`. An agent receives
the sensor findings as JSON and may explain, correlate, rank and name a
runbook action. In month 1 nothing acts automatically. In month 2 a short
whitelist of actions (`03_autonomy.sql`, not yet written) can run, gated by
`AUTONOMY_POLICY`, each one emailed before and after.

## What runs where

| Component | Object | Schedule (ET) | Model |
|---|---|---|---|
| Sensors | `GROCERY_OPS.SP_RUN_SENSORS(domain)` + 25 `V_CHECK_*` views | with every task below | none (SQL) |
| Alerts | `ALERT_INGESTION_RUN` (Sat/Sun every 6 h), `ALERT_TASK_FAILED` (every 6 h), `ALERT_BUDGET` (daily 07:30), serverless | see left | none |
| Ingestion agent | `SP_RUN_AGENT('ingestion')` | Fri 23:30, Sat 16:00, Sun 09:00 | Haiku 5.5 |
| Data quality & validation agent | `SP_RUN_AGENT('quality')` | daily 07:00, Sun 09:00, only for a new CRIT | Sonnet 5.5 |
| Cost monitoring agent | `SP_RUN_AGENT('cost')` | daily 07:00, only for a new CRIT | Haiku 5.5 |
| Job performance & observability agent | `SP_RUN_AGENT('performance')` | daily 07:00, only for a new CRIT | Sonnet 5.5 |
| Continuous improvement agent | `SP_RUN_AGENT('improvement')` — standing mandate (prompt v2, 2026-11-17): make the architecture cheaper and faster every week from evidence; calls `TOOL_GET_COST_HOTSPOTS` first (warehouse idle share, services, top queries, dynamic-table no-op refreshes, agent tokens, search, pipes, tasks, Fargate, guests); output CHEAPER / FASTER / CHECKLIST / WATCHLIST | Sun 09:00 | Opus 5.5 |
| Supervisor | `SP_RUN_AGENT('supervisor')`, `('supervisor','digest')` on Sundays | daily 07:00 only for a new CRIT; Sun 09:00 always | Sonnet 5.5 / Opus 5.5 (digest) |
| Tasks | `TASK_OPS_DAILY`, `TASK_OPS_FRI`, `TASK_OPS_SAT`, `TASK_OPS_WEEKLY` | as above | — |
| Control plane, read | Snowsight dashboard **Grocery Ops** (tile SQL in `Agent/ops/dashboard_tiles.sql`) over `GROCERY_OPS.*` and the semantic view `GROCERY_OPS.SV_OPS` | on open | — |
| Control plane, ask / change | Cortex Agent `GROCERY_OPS.GROCERY_OPS_AGENT` (Snowflake Intelligence); six mirror objects `GROCERY_OPS.AGENT_<DOMAIN>` on the Snowsight **AI & ML › Agents** page, kept in sync by `SP_SYNC_AGENT_OBJECTS()` | on demand | Sonnet 5.5 |
| Independent watcher | AWS Lambda `grocery-ops-watcher` → SNS `grocery-ops-alerts` → Proton (deployed 2026-11-15; `Orchestration/ops-watcher/`) | daily 09:00 | — |
| Scheduler alarm | CloudWatch `grocery-ingest-friday-never-started`: no EventBridge Scheduler attempt for 7 days → same SNS topic | continuous | — |
| Public guest app | Streamlit Community Cloud `Streamlit/guest_app/` as `SVC_GUEST_APP` / `GROCERY_GUEST_ROLE` on `GROCERY_GUEST_WH`; email-verified passwordless login (`02_guest_login.sql`, codes via the owner's Gmail); limits in `GROCERY_APP.GUEST_SETTING`; sensors `V_CHECK_GUEST_SPEND`, `V_CHECK_GUEST_LOGIN_CODES`, hourly `ALERT_GUEST_BUDGET`, weekly 5-credit `GROCERY_GUEST_MONITOR` (`Snowflake Scripts/Guest/01_guest_access.sql`, `Streamlit/guest_app/README.md`) | on demand | Sonnet 5.5 (shopper agent) |

All of it runs as `GROCERY_OPS_ROLE` on `GROCERY_OPS_WH` (X-Small, 60 s
auto-suspend) under `GROCERY_OPS_MONITOR` (2 credits/month). Scripts, in run
order: `Snowflake Scripts/Ops/01_ops_schema.sql` (role, warehouse, monitors,
tables, seeds), `02_ops_sensors.sql`, `03_ops_agents.sql`, `04_ops_alerts.sql`, `05_ops_watcher.sql`
(Snowflake side of the AWS watcher, prod only), `06_control_plane.sql` (semantic
view, control-plane agent, agent mirrors).
Each has a `sed` line in its header for the sandbox schema `GROCERY_DEV_OPS`.

## What each agent checks (the sensors behind it)

**Ingestion** — `run_missing` / `run_failed` (expected Friday 17:00 and
Saturday 09:00 runs vs `JOB_PERFORMANCE.ORCHESTRATION_JOB_RUNS`; a slot with
no row 10 h later is CRIT — this is the check that would have caught the Oct
17 – Nov 14 outage on day one), `kroger_store_coverage` (81 stores; Friday
phase ~44), `kroger_row_volume` / `walmart_row_volume` (vs 4-week median),
`pipe_not_running` (7 Snowpipes), `seasonal_file_missing` (in season only).

**Quality** — `source_freshness` (> 8 d warn, > 10 d crit), `price_outliers`
(≤ 0, > 50× the store's trailing median, > 5× last week), `promo_ge_regular`
share, `null_spike` on key columns (Walmart's 15–20 % no-price rows are
normal and excluded), `duplicate_rows`, `mart_integrity` (SQL ports of the
critical dbt tests), `parse_confidence_drift`, `forecast_sanity`.

**Cost** — `warehouse_daily_spike` and `service_daily_spike` (yesterday vs
28-day p90; Trust Center, Cortex and Snowpipe are services), `monthly_projection`
(per quota: total 20, COMPUTE 8, agent+ML 10, ops 2), `resource_monitor_used`,
`agent_token_budget` (the ops agents' own tokens).

**Performance** — `task_failed_or_missed` (incl. the Sunday forecast slot),
`dt_refresh_failed` and `dt_lag` (dynamic tables), `agent_wh_queueing`,
`agent_latency_p95`, `search_stale`, `eval_score` (from `AGENT_RUN_LOG`,
written by `Agent/evals/run_evals.py`), `feedback_low`.

**Supervisor** — `component_silent` (any registry component with a schedule
and no `OPS_RUN` within 1.5× its interval) plus everything above.

**Continuous improvement** — no sensors of its own; reads 28 days of metrics,
the registry and the runbook, proposes ≤ 3 changes a week with the arithmetic.

## Severity and what to do

- **CRIT** — an SLO is breached or data can be lost: a run missing, a pipe
  stopped, a task failed, a monitor ≥ 90 %, projection ≥ 100 % of quota.
  Expect an email within the hour (alerts) or at the next agent run. Act
  within a business day; the email names the runbook action.
- **WARN** — budget burning or quality drifting. Comes in the next agent
  email; no action needed the same day.
- **INFO** — recorded, never emailed.

Emails are `[grocery-ops][<domain>][<severity>] <date>`. Quiet domains send
nothing; the Sunday digest `[grocery-ops][supervisor][DIGEST]` always sends —
**a Monday morning without it means the ops layer itself is down.**

Known failure modes and their fixes are rows in `GROCERY_OPS.OPS_RUNBOOK`
(scheduler drop, pipe stopped, Kroger budget collision, Walmart 429, stale
dynamic table, failed forecast task, stale search, cost spike). Add a row
when you learn a new one; the agents read the table.

## The control plane (native Snowflake, since 2026-11-15)

The Streamlit Operations tab was retired the same day; nothing of ours sits
between you and the ops tables.

- **Dashboard** — Snowsight › Projects › Dashboards › *Grocery Ops*. Nine
  tiles (scorecards, registry, open findings, budget per monitor, credits per
  warehouse per day, recent runs, model policy, agent tokens by model, latest
  supervisor report). Snowsight has no DDL for dashboards, so the tile SQL
  lives in `Agent/ops/dashboard_tiles.sql`; build it once by pasting each
  block. Leave auto-refresh off (eight X-Small queries per open is the cost).
- **Ask** — `GROCERY_OPS.GROCERY_OPS_AGENT` in Snowflake Intelligence (or the
  Agents page chat): "did every agent run this week", "what is open",
  "credits vs the 20 ceiling", "what did the supervisor say". It answers
  through Cortex Analyst over the semantic view `SV_OPS` (components, runs,
  findings, checks, model policy, daily metrics, SLOs) plus the runbook and
  metric-history tools.
- **Change** — the same agent holds `set_model_policy`, `set_check` and
  `acknowledge_finding`, which call the audited procedures below. It is
  instructed to write only when you explicitly ask, to restate the change and
  to require a reason; that is a human-initiated action, so it stays inside
  the notify-only rule. The scheduled agents never get these tools.
- **Inventory** — Snowsight › AI & ML › Agents lists `GROCERY_OPS_AGENT`,
  the shopper agent and the six mirrors `AGENT_INGESTION … AGENT_SUPERVISOR`.
  A mirror is built from its `AGENT_REGISTRY` row and `MODEL_POLICY` by
  `SP_SYNC_AGENT_OBJECTS()`; the registry stays the source of truth and the
  scheduled runs still go through `SP_RUN_AGENT`. Each mirror can be
  test-driven in its chat with the three read-only tools.

## The Sunday weekly report (owner request 2026-11-17)

`TASK_OPS_WEEKLY` ends with `SP_RUN_AGENT('supervisor', 'digest')`, which
always emails the owner: subject `[grocery-ops][supervisor][DIGEST] weekly
report <date>`. Prompt v2 (`Agent/ops/prompts/agent_supervisor.md`) writes it
as: HEADLINE · THIS WEEK BY AREA (ingestion, data quality, cost, performance,
guest app & shopper agent, continuous improvement) · IMPLEMENTED THIS WEEK ·
OPEN ITEMS · NEXT WEEK. Its extra inputs:

- `GROCERY_OPS.OPS_CHANGELOG` — what shipped. Merged GitHub PRs land there via
  `python3 Agent/ops/log_merged_prs.py` (run after merging; `--days 90` to
  backfill, `--dry-run` to preview); anything else via
  `CALL GROCERY_OPS.SP_LOG_CHANGE(area, title, detail)`. Audited config changes
  (`CONFIG_AUDIT`) are included automatically. `V_CHANGES_THIS_WEEK` shows the
  7-day window the report sees.
- `GROCERY_APP.V_GUEST_WEEK` plus guest counts (sign-ups, pending, sessions,
  how sessions ended) for the guest block.

## Changing things (all audited in `CONFIG_AUDIT`)

- **Model for a task**: `CALL GROCERY_OPS.SP_SET_MODEL_POLICY('ops_cost', 'claude-sonnet-5-5', 'why')`
  or ask `GROCERY_OPS_AGENT`: "switch the cost agent to haiku because …" (it calls the
  same procedure). Takes effect on the next run. Then `CALL GROCERY_OPS.SP_SYNC_AGENT_OBJECTS()`
  so the Snowsight mirror shows the new model. Each row has a
  fallback model and a monthly token budget; `ENABLED = FALSE` is the per-agent
  kill switch.
- **Threshold or silence a check**: `CALL GROCERY_OPS.SP_SET_CHECK('walmart_row_volume', 'why', WARN_THRESHOLD => 60)`;
  `ENABLED => FALSE` disables; `SUPPRESS_HOURS` controls re-raising.
- **Acknowledge a finding**: `CALL GROCERY_OPS.SP_ACK_EVENT('<event_id>', 'note')`.
- **Agent instructions**: edit `Agent/ops/prompts/<agent>.md`, bump the
  version, copy into `03_ops_agents.sql`, run the sandbox variant, run the
  ops golden set (to be added under `Agent/ops/evals/`), then prod, then
  `CALL GROCERY_OPS.SP_SYNC_AGENT_OBJECTS()`.
- **A new check**: a `V_CHECK_<name>` view with the standard columns plus a
  row in `OPS_CHECK`; nothing else changes.
- Every change: sandbox (`GROCERY_DEV_OPS`) → PR `dev` → `main` with the
  verification pasted in → apply in prod. Agents and tasks never run
  `CREATE OR REPLACE`.

## Verifying the layer itself

- Run `CALL GROCERY_OPS.SP_RUN_SENSORS('all')` and read the JSON; every
  check appears either in `findings` or `ok_checks`.
- `SELECT * FROM GROCERY_OPS.V_REGISTRY_STATUS WHERE IS_SILENT` must be empty.
- Fire an alert by hand: `EXECUTE ALERT GROCERY_OPS.ALERT_BUDGET`, then check
  `INFORMATION_SCHEMA.ALERT_HISTORY` and your inbox.
- The regression that must always pass: in a sandbox copy with history,
  `V_CHECK_EXPECTED_RUNS` shows the Oct 16 – Nov 14 2026 slots as `run_missing`.
- Quarterly drill (`Agent/ops/drills.md`, to be written): suspend a sandbox
  pipe, skip a heartbeat, inject a cost spike, confirm the expected emails.

## Backup and recovery

Standard edition caps Time Travel at 1 day, so recovery is: S3 raw files are
the system of record (`s3://grocerydbtprojectrawdata`, versioning on) →
re-COPY through the pipes → `dbtg build --target dev --full-refresh` rebuilds
every mart. `GROCERY_OPS` tables are rebuildable from the scripts; events
and runs are history, not state the product depends on.

## Cost review and fixes (2026-11-29)

Thirty days of ACCOUNT_USAGE showed about 103 credits against the 20-credit budget. Where it went and
what changed (details in `~/.claude/plans/cost-and-agent-learning-review.md`):

| Item | 30-day credits | Cause | Fix |
|---|---|---|---|
| Snowpark Container Services | 27.4 | Four "Untitled" Streamlit scratch apps in the personal Snowsight workspace (`USER$…`), each a container on `SYSTEM_COMPUTE_POOL_CPU` that stays up 3 days after the last click | Dropped. Never create Streamlit files in Workspaces; the owner app is uploaded to a stage and runs on a warehouse. New check `service_daily_credits` flags any non-warehouse service over 15 credits/30 d (CRIT at 45). |
| Trust Center | 25.6 | Threat Intelligence scanner package scanning daily (~1.1 credits a scan) | Owner action in Snowsight: Monitoring → Trust Center → Scanner Packages → Threat Intelligence → weekly or off (no account-level SQL for the schedule). Security Essentials is free. |
| Serverless alerts | 12.9 | `ALERT_TASK_FAILED` scanned `ACCOUNT_USAGE.TASK_HISTORY` hourly (9.9); `ALERT_GUEST_BUDGET` hourly (2.4) | Task alert reads `INFORMATION_SCHEMA.TASK_HISTORY` every 6 h; guest alert every 3 h and only after a guest session in the last 4 h. |
| Cortex Agents | 14.3 | 9.3 was the 11-15 eval run; ops agents ~0.3/day on 50-80k-token contexts, and the cost agent timed out on every run | `SP_RUN_AGENT` skips a domain when nothing was raised or resolved since its last run and no un-acked CRIT is open; `cost_hotspots_28d` is pre-computed into the cost/improvement context (no tool round-trips); open findings capped at 30, agent reports at 1,500 chars; `ops_cost` budget 180 s. |

Sensor defects fixed the same day (they produced ~20 false CRIT events and 5-6 emails a day since 11-21):

- `dt_refresh_failed`: `SHOW DYNAMIC TABLES` returned an empty `scheduling_state` to the ops role (no MONITOR
  grant) and the sensor read '' as "not ACTIVE". MONITOR granted on all/future dynamic tables; '' is now unknown, not CRIT.
- `component_silent`: tasks never log `OPS_RUN` rows, so `V_REGISTRY_STATUS` said "has not run since ever".
  Tasks now report through `ACCOUNT_USAGE.TASK_HISTORY` matched on `RUNTIME_OBJECT`; `agent_ingestion` expects 168 h (Fri/Sat only).
- `resource_monitor_used`: `ACCOUNT_USAGE.RESOURCE_MONITORS` stopped being readable from the owner's-rights
  procedure on 11-27; the sensor now snapshots `SHOW RESOURCE MONITORS` into `OPS_MONITOR_SNAPSHOT`.
- `search_stale`: the ops role had no USAGE on the Cortex Search service; granted.
- Alert-raised events never resolved; they now close after 72 h (the sensors carry the persistent state).
- Transferring alert ownership suspends the alert: after any `GRANT OWNERSHIP ON ALL ALERTS`, `ALTER ALERT … RESUME` each one.

## How the agents learn (2026-11-29, `08_ops_memory.sql`)

Sensors still decide and humans still act; what changed is that an agent now starts from what already
happened instead of re-deriving it from raw rows.

- **Episodes.** Every agent run writes one row to `OPS_AGENT_MEMORY` (kind `episode`): the open findings it
  saw, the head of its report, model, prompt version, and an embedding
  (`SNOWFLAKE.CORTEX.EMBED_TEXT_768`, arctic-embed-m).
- **Retrieval.** Before `AGENT_RUN`, `SP_RUN_AGENT` adds to the context: `since_last_run` (what was raised or
  resolved since this agent's last run), `lessons` (the active rules), `finding_history` (per open finding: times
  seen in 90 days, times it resolved by itself, verdicts given) and `similar_episodes` (the five closest earlier
  runs and verdicts by cosine similarity, with how they turned out). Quiet domains are skipped entirely.
- **Verdicts.** `CALL GROCERY_OPS.SP_OPS_VERDICT('<event_id or memory_id>', 'confirmed | false_alarm | transient |
  fixed | ignored | noise_candidate | retired', 'note')`, or ask the control-plane agent ("mark finding X as a
  false alarm because …"). `false_alarm`, `fixed` and `transient` also close the finding. Automatic verdicts are
  facts only (`SP_OPS_AUTO_VERDICTS`, run by the daily sensors): a WARN/CRIT that resolved by itself within 24 h
  is `transient`; a (check, subject) raised 3+ times in 90 days with no human reaction becomes a `check_suppress`
  *proposal*.
- **Lessons and proposals.** Each agent ends its report with one fenced ```json block of up to a few one-line
  lessons and proposals. `SP_OPS_REMEMBER` stores lessons (a near-duplicate, cosine ≥ 0.92, confirms the existing
  lesson instead of adding one) and files proposals as `proposed` in `OPS_PROPOSAL`. The owner decides:
  `CALL GROCERY_OPS.SP_APPLY_PROPOSAL('<proposal_id>', 'approved' | 'rejected', 'why')`; approving goes through
  the audited `SP_SET_CHECK` or inserts the runbook row. Agents never apply anything.
- **Where to look.** `V_AGENT_LESSONS`, `V_FINDING_HISTORY`, `OPS_PROPOSAL`; dashboard tiles 9–11; the
  control-plane agent's tools `get_lessons`, `get_proposals`, `get_similar_episodes`, `record_verdict`,
  `decide_proposal`.
- **Cost.** One embedding per agent run and per verdict, a few hundred tokens each: under 0.05 credit a month.

## Not done yet (as of 2026-11-15)

- Build the Snowsight dashboard once from `dashboard_tiles.sql`.
  (`GROCERY_OPS_AGENT` was added to Snowflake Intelligence on 2026-11-15 with
  `ALTER SNOWFLAKE INTELLIGENCE SNOWFLAKE_INTELLIGENCE_OBJECT_DEFAULT ADD AGENT …`;
  the same line is in `06_control_plane.sql`.)
- A second CloudWatch alarm on `AWS/Scheduler TargetErrorCount ≥ 1` (would have
  caught the Oct 15 – Nov 13 failures on day one; needs one more alarm name in
  `Orchestration/ops-watcher/iam-deployer-policy.json`).
- `03_autonomy.sql` (month 2) and `Agent/ops/evals/` (ops golden set).
- `01_governance.sql` section 5 — dbt still runs as ACCOUNTADMIN; required
  before any autonomy is enabled.
- `record_run.py` Fargate minutes; `__sources.yml` freshness thresholds.

## Spend throttle (2026-12-20)

December was projecting 82 credits against 20. Dec 1-20 by source:

| Source | Credits | Status |
|---|---|---|
| `N8N_WH` (n8n workflow on `MINERVA_AGENTIC`, not this project) | 26.2 | stopped Dec 13; capped at 5 credits a month by `N8N_MONITOR` since Dec 20 |
| Workspace containers | 9.8 | stopped Dec 5 |
| Ops warehouse | 6.7 | throttled |
| Ops agent tokens | 4.7 | throttled |
| Serverless alerts | 2.5 | retimed |

The ops share was a loop: an open over-budget CRIT woke the cost agent and the
supervisor every day, and a false latency CRIT woke the performance agent.

- **Agents**: `OPS_SETTING.agent_mode = 'throttled'`. A daily agent runs only for
  a CRIT no email has covered and that did not already fire in the last 7 days.
  WARNs wait for the Sunday digest, which always runs. The improvement agent
  runs once a month. Undo with
  `UPDATE GROCERY_OPS.OPS_SETTING SET VALUE = 'normal' WHERE KEY = 'agent_mode'`.
- **Digest budget bug**: daily supervisor tokens counted against the digest's
  budget and would have silenced it on Dec 20. Budgets now count per model.
- **Sensors**: one `TASK_HISTORY` scan per run (`OPS_TASK_HISTORY`) instead of
  one per view; `agent_latency_p95` measures shopper queries only.
- **Alerts**: missing-run check on weekends only, budget check daily, guest
  spend read only after a guest session.
- **Warehouse**: `GROCERY_OPS_WH` on Generation 1, monitor quota 5 (was 10).
- **Emails**: a finding counts as emailed only when the email was sent.

Switches: `Snowflake Scripts/Ops/10_cost_throttle.sql`.
