-- On-demand refresh (2026-12-20): COMPUTE_WH and GROCERY_AGENT_WH wake only for work somebody asked for.
--
-- New prices land twice a week (Fri 17:00 ET and Sat 09:00 ET), but the marts had a 24-hour lag and the search
-- index a 1-day lag, so both warehouses woke every day to find nothing new. All dynamic tables now use
-- target_lag = DOWNSTREAM: with no scheduled consumer they refresh only when told to.
--   SP_REFRESH_MARTS()   refresh every mart and its upstream chain; call it after a manual load
--   TASK_REFRESH_MARTS   calls it Sat and Sun 05:30 ET, after each load and before the Sunday 06:00 forecast
-- The task is in GROCERY_ML because the ops alert and V_CHECK_TASKS watch that schema. Run as ACCOUNTADMIN.

USE ROLE ACCOUNTADMIN;

CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_MARTS.SP_REFRESH_MARTS()
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Refreshes every dynamic table in GROCERY_MARTS (upstream tables follow) plus int_kroger_unpriced_history. Call after a manual data load. One failing table does not stop the others; the call fails at the end if any did.'
EXECUTE AS OWNER
AS
$$
DECLARE
    n      INT := 0;
    failed VARCHAR := '';
    stmt   VARCHAR;
    refresh_failed EXCEPTION (-20001, 'one or more dynamic tables failed to refresh');
BEGIN
    LET tables CURSOR FOR
        SELECT TABLE_SCHEMA || '.' || TABLE_NAME AS T FROM GROCERYDBTPROJECT.INFORMATION_SCHEMA.TABLES
        WHERE IS_DYNAMIC = 'YES' AND (TABLE_SCHEMA = 'GROCERY_MARTS' OR (TABLE_SCHEMA = 'GROCERY_INTERMEDIATE' AND TABLE_NAME = 'DBT_INT_KROGER_UNPRICED_HISTORY'))
        ORDER BY 1;
    FOR r IN tables DO
        LET t VARCHAR := r.T;
        BEGIN
            stmt := 'ALTER DYNAMIC TABLE GROCERYDBTPROJECT.' || :t || ' REFRESH';
            EXECUTE IMMEDIATE :stmt;
            n := n + 1;
        EXCEPTION WHEN OTHER THEN
            failed := :failed || :t || ': ' || LEFT(:SQLERRM, 200) || '; ';
        END;
    END FOR;
    IF (failed <> '') THEN
        SYSTEM$LOG_ERROR(:failed);
        RAISE refresh_failed;
    END IF;
    RETURN OBJECT_CONSTRUCT('refreshed', :n);
END;
$$;

CREATE OR REPLACE TASK GROCERYDBTPROJECT.GROCERY_ML.TASK_REFRESH_MARTS
    WAREHOUSE = COMPUTE_WH
    SCHEDULE = 'USING CRON 30 5 * * SAT,SUN America/New_York'
    COMMENT = 'Sat and Sun 05:30 ET, after the Friday and Saturday loads: refresh all marts on demand'
AS
CALL GROCERYDBTPROJECT.GROCERY_MARTS.SP_REFRESH_MARTS();
GRANT MONITOR ON TASK GROCERYDBTPROJECT.GROCERY_ML.TASK_REFRESH_MARTS TO ROLE GROCERY_OPS_ROLE;
ALTER TASK GROCERYDBTPROJECT.GROCERY_ML.TASK_REFRESH_MARTS RESUME;

-- The Sunday task refreshes the index right after refilling its source; 8 days is only a backstop.
ALTER CORTEX SEARCH SERVICE GROCERYDBTPROJECT.GROCERY_SEMANTIC.PRODUCT_SEARCH SET TARGET_LAG = '8 days';
