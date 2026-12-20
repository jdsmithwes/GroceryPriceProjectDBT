-- Ops layer: spend throttle (2026-12-20).
--
-- December was on course for 82 credits against 20. Measured Dec 1-20: N8N_WH 26.2 (another project, stopped
-- Dec 13), workspace containers 9.8 (stopped Dec 5), and this ops layer 6.7 warehouse + 4.7 agent tokens + 2.5
-- alerts. The ops part was a loop: the open over-budget CRIT woke the cost agent and the supervisor every day.
-- This script holds the switches; the logic is in 02 (sensors), 03 (SP_RUN_AGENT), 04 and Guest/01 (alerts).
-- Run as ACCOUNTADMIN after 01-09.

USE ROLE ACCOUNTADMIN;

-- 1. Agents only for a CRIT no email has covered; digest weekly, improvement agent monthly.
--    Back to every wake-up: UPDATE ... SET VALUE = 'normal' WHERE KEY = 'agent_mode'.
MERGE INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_SETTING t
USING (SELECT 'agent_mode' AS KEY, 'throttled' AS VALUE, 'throttled = daily agents run only for a new CRIT, improvement monthly; normal = run whenever findings changed. The Sunday digest always runs.' AS DESCRIPTION) s
ON t.KEY = s.KEY
WHEN MATCHED THEN UPDATE SET VALUE = s.VALUE, DESCRIPTION = s.DESCRIPTION, UPDATED_AT = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT (KEY, VALUE, DESCRIPTION) VALUES (s.KEY, s.VALUE, s.DESCRIPTION);

-- 2. Token backstops, in case the throttle is switched off
UPDATE GROCERYDBTPROJECT.GROCERY_OPS.MODEL_POLICY
   SET MONTHLY_TOKEN_BUDGET = CASE MODEL_TASK WHEN 'ops_quality' THEN 1000000 WHEN 'ops_performance' THEN 1000000
                                              WHEN 'ops_supervisor' THEN 1500000 WHEN 'ops_digest' THEN 500000
                                              WHEN 'ops_improvement' THEN 200000 END,
       UPDATED_AT = CURRENT_TIMESTAMP(), UPDATED_BY = CURRENT_USER()
 WHERE MODEL_TASK IN ('ops_quality', 'ops_performance', 'ops_supervisor', 'ops_digest', 'ops_improvement');

-- 3. Warehouse: the ops warehouse mostly waits on model calls and metadata scans, so it gains nothing from
--    Generation 2 (1.35 credits/h on XS); Generation 1 bills 1.0. Hard cap 5 credits a month, was 10.
--    PROD ONLY: account-level objects, skip in the sandbox.
ALTER WAREHOUSE GROCERY_OPS_WH SET GENERATION = '1';
ALTER RESOURCE MONITOR GROCERY_OPS_MONITOR SET CREDIT_QUOTA = 5;

-- 4. CREATE OR REPLACE TASK dropped this grant on 2026-11-30, so a failed Sunday forecast could not raise an alert
GRANT MONITOR ON TASK GROCERYDBTPROJECT.GROCERY_ML.TASK_WEEKLY_PRICE_FORECAST TO ROLE GROCERY_OPS_ROLE;
