-- Grocery ops layer — part 8: agent memory (episodes, verdicts, lessons, proposals).
--
-- Why (2026-11-29 review): the agents re-derived the same conclusions from raw
-- rows on every run and kept repeating stale diagnoses, because nothing told
-- them what had already happened. This file gives them memory:
--
--   OPS_AGENT_MEMORY   one row per agent run (episode), per owner/auto verdict,
--                      and per lesson; each row has an embedding so a run can
--                      retrieve the five most similar earlier episodes.
--   OPS_PROPOSAL       changes an agent wants (check threshold / suppression,
--                      runbook rows); the owner approves or rejects; applying
--                      goes through the audited SP_SET_CHECK / OPS_RUNBOOK.
--   V_FINDING_HISTORY  per (check, subject): how often it appeared in 90 days,
--                      how often it resolved by itself, and the verdicts given.
--   V_AGENT_LESSONS    the active one-line rules every agent receives.
--
-- The rule "sensors decide, agents explain, humans act" is unchanged: an agent
-- can only *propose*; SP_APPLY_PROPOSAL is a human call. Automatic verdicts
-- are limited to facts (a finding resolved on its own inside 24 h is
-- 'transient'; one that reopened three times with no human reaction becomes a
-- suppression *proposal*).
--
-- Embeddings: SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5')
-- on a few hundred characters per run: well under 0.05 credit a month.
--
-- Sandbox variant: sed -E 's/GROCERY_OPS([^_A-Za-z0-9]|$)/GROCERY_DEV_OPS\1/g; s/GROCERY_OPS_WH/COMPUTE_WH/g; /^-- PROD ONLY/,$d'

USE ROLE ACCOUNTADMIN;
USE WAREHOUSE GROCERY_OPS_WH;

------------------------------------------------------------------------------
-- 1. Tables
------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY (
    MEMORY_ID      VARCHAR DEFAULT UUID_STRING() PRIMARY KEY,
    KIND           VARCHAR NOT NULL COMMENT 'episode (one agent run) | verdict (owner or automatic outcome for one finding) | lesson (a one-line rule)',
    DOMAIN         VARCHAR,
    AGENT_NAME     VARCHAR,
    RUN_ID         VARCHAR COMMENT 'OPS_RUN.RUN_ID that produced the row',
    EVENT_ID       VARCHAR COMMENT 'OPS_EVENT.EVENT_ID for a verdict on one finding',
    FINGERPRINTS   ARRAY   COMMENT 'OPS_EVENT fingerprints the row is about',
    SUMMARY        VARCHAR COMMENT 'What was seen (episode: the open findings; verdict: the finding; lesson: the rule)',
    DIAGNOSIS      VARCHAR COMMENT 'Episode: the agent''s report head',
    OUTCOME        VARCHAR DEFAULT 'pending' COMMENT 'pending | confirmed | false_alarm | transient | fixed | ignored | noise_candidate',
    OWNER_NOTE     VARCHAR,
    CONFIRMATIONS  NUMBER  DEFAULT 0 COMMENT 'Lessons: times re-stated or confirmed',
    RETIRED        BOOLEAN DEFAULT FALSE,
    PROMPT_VERSION VARCHAR,
    MODEL          VARCHAR,
    CREATED_BY     VARCHAR DEFAULT CURRENT_USER(),
    CREATED_AT     TIMESTAMP_TZ DEFAULT CURRENT_TIMESTAMP(),
    UPDATED_AT     TIMESTAMP_TZ DEFAULT CURRENT_TIMESTAMP(),
    EMBEDDING      VECTOR(FLOAT, 768)
);

CREATE TABLE IF NOT EXISTS GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL (
    PROPOSAL_ID  VARCHAR DEFAULT UUID_STRING() PRIMARY KEY,
    KIND         VARCHAR NOT NULL COMMENT 'check_threshold | check_suppress | check_disable | runbook_draft | seed_row',
    TARGET       VARCHAR NOT NULL COMMENT 'OPS_CHECK.CHECK_NAME or runbook TOPIC',
    PAYLOAD      VARIANT COMMENT 'check_*: {warn, crit, suppress_hours, enabled, subject}; runbook_draft: {symptom, known_cause, fix}; seed_row: {row} = one CSV line for the master data seed named in TARGET (applied by a git PR, never here)',
    RATIONALE    VARCHAR,
    STATUS       VARCHAR DEFAULT 'proposed' COMMENT 'proposed | applied | rejected',
    CREATED_BY   VARCHAR COMMENT 'agent name or auto',
    RUN_ID       VARCHAR,
    CREATED_AT   TIMESTAMP_TZ DEFAULT CURRENT_TIMESTAMP(),
    DECIDED_AT   TIMESTAMP_TZ,
    DECIDED_BY   VARCHAR,
    DECISION_NOTE VARCHAR
);

------------------------------------------------------------------------------
-- 2. Views
------------------------------------------------------------------------------
CREATE OR REPLACE VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_AGENT_LESSONS AS
SELECT MEMORY_ID, SUMMARY AS LESSON, CONFIRMATIONS, CREATED_AT::DATE AS SINCE, CREATED_BY, DOMAIN
FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY
WHERE KIND = 'lesson' AND NOT RETIRED
ORDER BY CONFIRMATIONS DESC, CREATED_AT DESC
LIMIT 20;

CREATE OR REPLACE VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_FINDING_HISTORY AS
-- one row per (check, subject) seen in the last 90 days
WITH ev AS (
    SELECT CHECK_NAME, COALESCE(SUBJECT, '-') AS SUBJECT, FINGERPRINT, STATUS, FIRST_SEEN_AT, RESOLVED_AT, ACKED_AT
    FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_EVENT
    WHERE SOURCE IN ('sensor', 'alert') AND DETECTED_AT >= DATEADD(day, -90, CURRENT_TIMESTAMP())
), v AS (
    SELECT f.value::STRING AS FINGERPRINT, m.OUTCOME
    FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY m, LATERAL FLATTEN(INPUT => m.FINGERPRINTS) f
    WHERE m.KIND = 'verdict' AND m.OUTCOME <> 'pending'
)
SELECT ev.CHECK_NAME, ev.SUBJECT,
       COUNT(*) AS TIMES_SEEN_90D,
       COUNT_IF(ev.STATUS = 'resolved' AND ev.ACKED_AT IS NULL) AS AUTO_RESOLVED,
       COUNT_IF(ev.ACKED_AT IS NOT NULL) AS ACKED,
       COUNT_IF(ev.STATUS = 'open') AS OPEN_NOW,
       MIN(ev.FIRST_SEEN_AT) AS FIRST_SEEN, MAX(ev.FIRST_SEEN_AT) AS LAST_SEEN,
       (SELECT ARRAY_AGG(DISTINCT v.OUTCOME) FROM v WHERE SPLIT_PART(v.FINGERPRINT, '|', 1) = ev.CHECK_NAME
           AND SPLIT_PART(v.FINGERPRINT, '|', 2) = ev.SUBJECT) AS VERDICTS
FROM ev
GROUP BY 1, 2;

------------------------------------------------------------------------------
-- 3. Remember an agent run (called by SP_RUN_AGENT; never fails the run)
------------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.SP_OPS_REMEMBER(
    RUN_ID VARCHAR, DOMAIN VARCHAR, AGENT_NAME VARCHAR, SUMMARY VARCHAR, RESPONSE VARCHAR,
    PROMPT_VERSION VARCHAR, MODEL VARCHAR, MODE VARCHAR DEFAULT 'daily')
RETURNS VARIANT LANGUAGE SQL
COMMENT = 'Writes the episode row for one agent run (with embedding) and, when the response ends with a ```json block, records its lessons (deduplicated by similarity) and proposals (status proposed). Agents never apply anything.'
EXECUTE AS OWNER
AS
$$
DECLARE
    mem_id    VARCHAR := UUID_STRING();
    block     VARCHAR;
    js        VARIANT;
    n_lessons NUMBER := 0; n_props NUMBER := 0; n_merged NUMBER := 0;
BEGIN
    -- the episode: what was open (SUMMARY) and what the agent said (RESPONSE head)
    INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY
        (MEMORY_ID, KIND, DOMAIN, AGENT_NAME, RUN_ID, FINGERPRINTS, SUMMARY, DIAGNOSIS, PROMPT_VERSION, MODEL, CREATED_BY, EMBEDDING)
    SELECT :mem_id, 'episode', :DOMAIN, :AGENT_NAME, :RUN_ID,
           (SELECT ARRAY_AGG(FINGERPRINT) FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_EVENT
             WHERE STATUS IN ('open', 'acked') AND SOURCE IN ('sensor', 'alert') AND (:DOMAIN IN ('supervisor', 'improvement') OR DOMAIN = :DOMAIN)),
           LEFT(COALESCE(:SUMMARY, '(no open findings)'), 2000), LEFT(:RESPONSE, 3000), :PROMPT_VERSION, :MODEL, :AGENT_NAME,
           SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5',
               LEFT(COALESCE(:SUMMARY, '') || '\n' || COALESCE(:RESPONSE, ''), 2000));

    -- lessons and proposals: only from a trailing ```json {...} ``` block
    block := REGEXP_SUBSTR(:RESPONSE, '```json\\s*(\\{.*\\})\\s*```', 1, 1, 'es', 1);
    IF (block IS NOT NULL) THEN
        js := TRY_PARSE_JSON(:block);
    END IF;
    IF (js IS NOT NULL) THEN
        -- lessons: one-line rules; a near-duplicate (cosine >= 0.92) confirms the existing lesson instead
        LET lessons CURSOR FOR
            SELECT LEFT(TRIM(l.value:text::STRING), 400) AS txt, LEFT(l.value:evidence::STRING, 300) AS ev
            FROM TABLE(FLATTEN(INPUT => PARSE_JSON(?):lessons)) l WHERE LENGTH(TRIM(l.value:text::STRING)) >= 20 LIMIT 5;
        OPEN lessons USING (js::STRING);
        FOR r IN lessons DO
            LET txt VARCHAR := r.txt;
            LET ev  VARCHAR := r.ev;
            LET dup VARCHAR := (
                WITH q AS (SELECT SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5', :txt) AS v)
                SELECT m.MEMORY_ID FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY m, q
                WHERE m.KIND = 'lesson' AND NOT m.RETIRED AND m.EMBEDDING IS NOT NULL
                  AND VECTOR_COSINE_SIMILARITY(m.EMBEDDING, q.v) >= 0.92
                ORDER BY VECTOR_COSINE_SIMILARITY(m.EMBEDDING, q.v) DESC LIMIT 1);
            IF (dup IS NOT NULL) THEN
                UPDATE GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY SET CONFIRMATIONS = CONFIRMATIONS + 1, UPDATED_AT = CURRENT_TIMESTAMP() WHERE MEMORY_ID = :dup;
                n_merged := n_merged + 1;
            ELSE
                INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY (KIND, DOMAIN, AGENT_NAME, RUN_ID, SUMMARY, OWNER_NOTE, PROMPT_VERSION, MODEL, CREATED_BY, EMBEDDING)
                SELECT 'lesson', :DOMAIN, :AGENT_NAME, :RUN_ID, :txt, :ev, :PROMPT_VERSION, :MODEL, :AGENT_NAME,
                       SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5', :txt);
                n_lessons := n_lessons + 1;
            END IF;
        END FOR;
        CLOSE lessons;

        -- proposals: never applied here; one open proposal per (kind, target)
        INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL (KIND, TARGET, PAYLOAD, RATIONALE, CREATED_BY, RUN_ID)
        SELECT p.value:kind::STRING, COALESCE(p.value:check::STRING, p.value:topic::STRING, p.value:seed::STRING),
               OBJECT_DELETE(p.value, 'kind', 'why'), LEFT(p.value:why::STRING, 1000), :AGENT_NAME, :RUN_ID
        FROM TABLE(FLATTEN(INPUT => :js:proposals)) p
        WHERE p.value:kind::STRING IN ('check_threshold', 'check_suppress', 'check_disable', 'runbook_draft', 'seed_row')
          AND COALESCE(p.value:check::STRING, p.value:topic::STRING, p.value:seed::STRING) IS NOT NULL
          AND (p.value:kind::STRING <> 'seed_row'
               OR (p.value:seed::STRING IN ('brand_alias', 'brand_master', 'retailer_category_crosswalk') AND p.value:row::STRING IS NOT NULL))
          AND NOT EXISTS (SELECT 1 FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL x
                           WHERE x.STATUS = 'proposed' AND x.KIND = p.value:kind::STRING
                             AND x.TARGET = COALESCE(p.value:check::STRING, p.value:topic::STRING, p.value:seed::STRING)
                             AND (x.KIND <> 'seed_row' OR x.PAYLOAD:row::STRING = p.value:row::STRING))
        LIMIT 5;
        n_props := SQLROWCOUNT;
    END IF;
    RETURN OBJECT_CONSTRUCT('memory_id', :mem_id, 'lessons_new', :n_lessons, 'lessons_confirmed', :n_merged, 'proposals_new', :n_props);
EXCEPTION WHEN OTHER THEN
    RETURN OBJECT_CONSTRUCT('memory_id', :mem_id, 'error', :SQLERRM);
END;
$$;

------------------------------------------------------------------------------
-- 4. Verdicts: the owner (or the control-plane agent on the owner's request)
--    says how a finding or a memory row turned out. Human-requested write.
------------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.SP_OPS_VERDICT(TARGET_ID VARCHAR, VERDICT VARCHAR, NOTE VARCHAR DEFAULT NULL)
RETURNS VARIANT LANGUAGE SQL
COMMENT = 'Record how a finding (OPS_EVENT.EVENT_ID) or a memory row (MEMORY_ID) turned out: confirmed | false_alarm | transient | fixed | ignored | noise_candidate | retired. The verdict becomes memory the agents retrieve on later runs. Audited.'
EXECUTE AS CALLER
AS
$$
DECLARE
    v        VARCHAR := LOWER(TRIM(:VERDICT));
    ev_row   VARIANT; mem_kind VARCHAR; mem_id VARCHAR;
BEGIN
    IF (v NOT IN ('confirmed', 'false_alarm', 'transient', 'fixed', 'ignored', 'noise_candidate', 'retired')) THEN
        RETURN OBJECT_CONSTRUCT('error', 'verdict must be one of confirmed, false_alarm, transient, fixed, ignored, noise_candidate, retired');
    END IF;
    SELECT OBJECT_CONSTRUCT(*) INTO :ev_row FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_EVENT WHERE EVENT_ID = :TARGET_ID;
    IF (ev_row IS NOT NULL) THEN
        -- a finding: close it for false_alarm / fixed / transient, acknowledge otherwise
        UPDATE GROCERYDBTPROJECT.GROCERY_OPS.OPS_EVENT
           SET STATUS = IFF(STATUS IN ('open', 'acked') AND :v IN ('false_alarm', 'fixed', 'transient'), 'resolved', IFF(STATUS = 'open', 'acked', STATUS)),
               RESOLVED_AT = IFF(STATUS IN ('open', 'acked') AND :v IN ('false_alarm', 'fixed', 'transient'), CURRENT_TIMESTAMP(), RESOLVED_AT),
               ACKED_BY = CURRENT_USER(), ACKED_AT = CURRENT_TIMESTAMP(),
               MESSAGE = MESSAGE || ' | verdict: ' || :v || IFF(:NOTE IS NULL, '', ' (' || :NOTE || ')')
         WHERE EVENT_ID = :TARGET_ID;
        mem_id := UUID_STRING();
        INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY (MEMORY_ID, KIND, DOMAIN, EVENT_ID, FINGERPRINTS, SUMMARY, OUTCOME, OWNER_NOTE, CREATED_BY, EMBEDDING)
        SELECT :mem_id, 'verdict', :ev_row:DOMAIN::STRING, :TARGET_ID, ARRAY_CONSTRUCT(:ev_row:FINGERPRINT::STRING),
               LEFT(:ev_row:CHECK_NAME::STRING || ' ' || COALESCE(:ev_row:SUBJECT::STRING, '') || ': ' || COALESCE(:ev_row:MESSAGE::STRING, ''), 1500),
               :v, :NOTE, CURRENT_USER(),
               SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5',
                   LEFT(:ev_row:CHECK_NAME::STRING || ' ' || COALESCE(:ev_row:SUBJECT::STRING, '') || ': ' || COALESCE(:ev_row:MESSAGE::STRING, '') || ' -> ' || :v || ' ' || COALESCE(:NOTE, ''), 1500));
        INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.CONFIG_AUDIT (TABLE_NAME, KEY_VALUE, OLD_ROW, NEW_ROW, REASON)
        SELECT 'OPS_EVENT', :TARGET_ID, :ev_row, OBJECT_CONSTRUCT('verdict', :v, 'memory_id', :mem_id), :NOTE;
        RETURN OBJECT_CONSTRUCT('event_id', :TARGET_ID, 'verdict', :v, 'memory_id', :mem_id);
    END IF;

    SELECT KIND INTO :mem_kind FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY WHERE MEMORY_ID = :TARGET_ID;
    IF (mem_kind IS NULL) THEN RETURN OBJECT_CONSTRUCT('error', 'no finding or memory row with id ' || :TARGET_ID); END IF;
    UPDATE GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY
       SET OUTCOME = IFF(:v = 'retired', OUTCOME, :v),
           RETIRED = IFF(:v IN ('retired', 'false_alarm') AND KIND = 'lesson', TRUE, RETIRED),
           CONFIRMATIONS = IFF(:v = 'confirmed' AND KIND = 'lesson', CONFIRMATIONS + 1, CONFIRMATIONS),
           OWNER_NOTE = COALESCE(:NOTE, OWNER_NOTE), UPDATED_AT = CURRENT_TIMESTAMP()
     WHERE MEMORY_ID = :TARGET_ID;
    INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.CONFIG_AUDIT (TABLE_NAME, KEY_VALUE, NEW_ROW, REASON)
    SELECT 'OPS_AGENT_MEMORY', :TARGET_ID, OBJECT_CONSTRUCT('kind', :mem_kind, 'verdict', :v), :NOTE;
    RETURN OBJECT_CONSTRUCT('memory_id', :TARGET_ID, 'kind', :mem_kind, 'verdict', :v);
END;
$$;

CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.SP_OPS_ADD_LESSON(TEXT VARCHAR, NOTE VARCHAR DEFAULT NULL)
RETURNS VARIANT LANGUAGE SQL
COMMENT = 'Owner-authored lesson: a one-line rule every agent receives from the next run on. Human-requested write; audited.'
EXECUTE AS CALLER
AS
$$
DECLARE mem_id VARCHAR := UUID_STRING();
BEGIN
    IF (LENGTH(TRIM(:TEXT)) < 20) THEN RETURN OBJECT_CONSTRUCT('error', 'a lesson needs at least 20 characters'); END IF;
    INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY (MEMORY_ID, KIND, SUMMARY, OUTCOME, OWNER_NOTE, CONFIRMATIONS, CREATED_BY, EMBEDDING)
    SELECT :mem_id, 'lesson', LEFT(TRIM(:TEXT), 400), 'confirmed', :NOTE, 1, CURRENT_USER(),
           SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5', LEFT(TRIM(:TEXT), 400));
    INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.CONFIG_AUDIT (TABLE_NAME, KEY_VALUE, NEW_ROW, REASON)
    SELECT 'OPS_AGENT_MEMORY', :mem_id, OBJECT_CONSTRUCT('kind', 'lesson', 'text', LEFT(TRIM(:TEXT), 400)), :NOTE;
    RETURN OBJECT_CONSTRUCT('memory_id', :mem_id, 'lesson', LEFT(TRIM(:TEXT), 400));
END;
$$;

------------------------------------------------------------------------------
-- 5. Automatic verdicts (facts only). Called by SP_RUN_SENSORS('all').
------------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.SP_OPS_AUTO_VERDICTS()
RETURNS VARIANT LANGUAGE SQL
COMMENT = 'Facts the sensors can establish alone: a finding that resolved by itself within 24 h = transient; a (check, subject) that reopened 3+ times in 30 days with no human reaction -> a check_suppress PROPOSAL (never applied here).'
EXECUTE AS OWNER
AS
$$
DECLARE n_transient NUMBER := 0; n_props NUMBER := 0;
BEGIN
    INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY (KIND, DOMAIN, EVENT_ID, FINGERPRINTS, SUMMARY, OUTCOME, OWNER_NOTE, CREATED_BY, EMBEDDING)
    SELECT 'verdict', e.DOMAIN, e.EVENT_ID, ARRAY_CONSTRUCT(e.FINGERPRINT),
           LEFT(e.CHECK_NAME || ' ' || COALESCE(e.SUBJECT, '') || ': ' || COALESCE(e.MESSAGE, ''), 1500),
           'transient', 'resolved by itself ' || ROUND(TIMESTAMPDIFF(minute, e.FIRST_SEEN_AT, e.RESOLVED_AT) / 60.0, 1) || ' h after first seen, no human action', 'auto',
           SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5', LEFT(e.CHECK_NAME || ' ' || COALESCE(e.SUBJECT, '') || ': ' || COALESCE(e.MESSAGE, '') || ' -> transient', 1500))
    FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_EVENT e
    WHERE e.SOURCE = 'sensor' AND e.STATUS = 'resolved' AND e.ACKED_AT IS NULL
      AND e.RESOLVED_AT >= DATEADD(day, -7, CURRENT_TIMESTAMP())
      AND e.RESOLVED_AT <= DATEADD(hour, 24, e.FIRST_SEEN_AT)
      AND e.SEVERITY IN ('WARN', 'CRIT')
      AND NOT EXISTS (SELECT 1 FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY m WHERE m.KIND = 'verdict' AND m.EVENT_ID = e.EVENT_ID)
    LIMIT 50;
    n_transient := SQLROWCOUNT;

    INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL (KIND, TARGET, PAYLOAD, RATIONALE, CREATED_BY)
    SELECT 'check_suppress', h.CHECK_NAME,
           OBJECT_CONSTRUCT('subject', h.SUBJECT, 'times_seen_90d', h.TIMES_SEEN_90D, 'auto_resolved', h.AUTO_RESOLVED, 'suppress_hours', 168),
           h.CHECK_NAME || ' on ' || h.SUBJECT || ' was raised ' || h.TIMES_SEEN_90D || ' times (' || h.AUTO_RESOLVED || ' resolved by themselves) with no acknowledgement or verdict: likely noise. Suggest SUPPRESS_HOURS 168 or a looser threshold; or give it a verdict so the agents stop treating it as new.',
           'auto'
    FROM GROCERYDBTPROJECT.GROCERY_OPS.V_FINDING_HISTORY h
    WHERE h.LAST_SEEN >= DATEADD(day, -30, CURRENT_TIMESTAMP()) AND h.TIMES_SEEN_90D >= 3 AND h.ACKED = 0
      AND (h.VERDICTS IS NULL OR ARRAY_SIZE(ARRAY_EXCEPT(h.VERDICTS, ARRAY_CONSTRUCT('transient'))) = 0)
      AND NOT EXISTS (SELECT 1 FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL p WHERE p.KIND = 'check_suppress' AND p.TARGET = h.CHECK_NAME AND p.STATUS = 'proposed')
      AND NOT EXISTS (SELECT 1 FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL p WHERE p.KIND = 'check_suppress' AND p.TARGET = h.CHECK_NAME AND p.STATUS = 'rejected' AND p.DECIDED_AT >= DATEADD(day, -60, CURRENT_TIMESTAMP()))
    QUALIFY ROW_NUMBER() OVER (PARTITION BY h.CHECK_NAME ORDER BY h.TIMES_SEEN_90D DESC) = 1
    LIMIT 5;
    n_props := SQLROWCOUNT;
    RETURN OBJECT_CONSTRUCT('transient_verdicts', :n_transient, 'suppress_proposals', :n_props);
END;
$$;

------------------------------------------------------------------------------
-- 6. Proposals: the owner decides. Human-requested write.
------------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.SP_APPLY_PROPOSAL(PROPOSAL_ID VARCHAR, DECISION VARCHAR, NOTE VARCHAR DEFAULT NULL)
RETURNS VARIANT LANGUAGE SQL
COMMENT = 'Approve (applies through the audited SP_SET_CHECK or inserts the runbook row) or reject one OPS_PROPOSAL. The only way a proposal changes anything.'
EXECUTE AS CALLER
AS
$$
DECLARE p VARIANT; d VARCHAR := LOWER(TRIM(:DECISION)); applied VARIANT;
BEGIN
    IF (d NOT IN ('approved', 'approve', 'rejected', 'reject')) THEN RETURN OBJECT_CONSTRUCT('error', 'decision must be approved or rejected'); END IF;
    SELECT OBJECT_CONSTRUCT(*) INTO :p FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL WHERE PROPOSAL_ID = :PROPOSAL_ID AND STATUS = 'proposed';
    IF (p IS NULL) THEN RETURN OBJECT_CONSTRUCT('error', 'no open proposal ' || :PROPOSAL_ID); END IF;
    IF (d IN ('rejected', 'reject')) THEN
        UPDATE GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL SET STATUS = 'rejected', DECIDED_AT = CURRENT_TIMESTAMP(), DECIDED_BY = CURRENT_USER(), DECISION_NOTE = :NOTE WHERE PROPOSAL_ID = :PROPOSAL_ID;
        INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.CONFIG_AUDIT (TABLE_NAME, KEY_VALUE, OLD_ROW, NEW_ROW, REASON) SELECT 'OPS_PROPOSAL', :PROPOSAL_ID, :p, OBJECT_CONSTRUCT('status', 'rejected'), :NOTE;
        RETURN OBJECT_CONSTRUCT('proposal_id', :PROPOSAL_ID, 'status', 'rejected');
    END IF;
    CASE (:p:KIND::STRING)
        WHEN 'check_threshold' THEN
            CALL GROCERYDBTPROJECT.GROCERY_OPS.SP_SET_CHECK(:p:TARGET::STRING, 'proposal ' || :PROPOSAL_ID || ': ' || COALESCE(:NOTE, :p:RATIONALE::STRING),
                 NULL, :p:PAYLOAD:warn::NUMBER, :p:PAYLOAD:crit::NUMBER, :p:PAYLOAD:suppress_hours::NUMBER) INTO :applied;
        WHEN 'check_suppress' THEN
            CALL GROCERYDBTPROJECT.GROCERY_OPS.SP_SET_CHECK(:p:TARGET::STRING, 'proposal ' || :PROPOSAL_ID || ': ' || COALESCE(:NOTE, :p:RATIONALE::STRING),
                 NULL, NULL, NULL, COALESCE(:p:PAYLOAD:suppress_hours::NUMBER, 168)) INTO :applied;
        WHEN 'check_disable' THEN
            CALL GROCERYDBTPROJECT.GROCERY_OPS.SP_SET_CHECK(:p:TARGET::STRING, 'proposal ' || :PROPOSAL_ID || ': ' || COALESCE(:NOTE, :p:RATIONALE::STRING), FALSE) INTO :applied;
        WHEN 'runbook_draft' THEN
            INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_RUNBOOK (TOPIC, SYMPTOM, KNOWN_CAUSE, FIX, ACTION_NAME, SOURCE_DOC)
            SELECT :p:TARGET::STRING, :p:PAYLOAD:symptom::STRING, :p:PAYLOAD:known_cause::STRING, :p:PAYLOAD:fix::STRING, 'human', 'proposal ' || :PROPOSAL_ID || ' approved ' || CURRENT_DATE();
            applied := OBJECT_CONSTRUCT('runbook_topic', :p:TARGET::STRING);
        WHEN 'seed_row' THEN
            -- master data seeds live in git: approval records the decision; the
            -- owner pastes PAYLOAD.row into seeds/<TARGET>.csv and opens a PR
            applied := OBJECT_CONSTRUCT('seed', :p:TARGET::STRING, 'row', :p:PAYLOAD:row::STRING,
                                        'next_step', 'add the row to DBT Transformations/grocery_price_project/seeds/' || :p:TARGET::STRING || '.csv and build it (sandbox, then prod)');
        ELSE
            RETURN OBJECT_CONSTRUCT('error', 'unknown proposal kind ' || :p:KIND::STRING);
    END CASE;
    IF (applied:error IS NOT NULL) THEN RETURN applied; END IF;
    UPDATE GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL SET STATUS = 'applied', DECIDED_AT = CURRENT_TIMESTAMP(), DECIDED_BY = CURRENT_USER(), DECISION_NOTE = :NOTE WHERE PROPOSAL_ID = :PROPOSAL_ID;
    INSERT INTO GROCERYDBTPROJECT.GROCERY_OPS.CONFIG_AUDIT (TABLE_NAME, KEY_VALUE, OLD_ROW, NEW_ROW, REASON) SELECT 'OPS_PROPOSAL', :PROPOSAL_ID, :p, :applied, :NOTE;
    RETURN OBJECT_CONSTRUCT('proposal_id', :PROPOSAL_ID, 'status', 'applied', 'result', :applied);
END;
$$;

------------------------------------------------------------------------------
-- 7. Read tools for the control-plane agent
------------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.TOOL_GET_LESSONS()
RETURNS VARIANT LANGUAGE SQL COMMENT = 'Active lessons (one-line rules learned from past runs and verdicts), most confirmed first.'
EXECUTE AS OWNER
AS
$$
BEGIN
    RETURN (SELECT COALESCE(ARRAY_AGG(OBJECT_CONSTRUCT('memory_id', MEMORY_ID, 'lesson', LESSON, 'confirmations', CONFIRMATIONS, 'since', SINCE, 'by', CREATED_BY)), ARRAY_CONSTRUCT())
            FROM GROCERYDBTPROJECT.GROCERY_OPS.V_AGENT_LESSONS);
END;
$$;

CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.TOOL_GET_PROPOSALS(STATUS VARCHAR DEFAULT 'proposed')
RETURNS VARIANT LANGUAGE SQL COMMENT = 'Agent proposals (check thresholds, suppressions, runbook drafts) with their status; default the open ones.'
EXECUTE AS OWNER
AS
$$
BEGIN
    RETURN (SELECT COALESCE(ARRAY_AGG(OBJECT_CONSTRUCT('proposal_id', PROPOSAL_ID, 'kind', KIND, 'target', TARGET, 'payload', PAYLOAD, 'rationale', RATIONALE,
                                   'status', STATUS, 'by', CREATED_BY, 'created_at', CREATED_AT)) WITHIN GROUP (ORDER BY CREATED_AT DESC), ARRAY_CONSTRUCT())
            FROM (SELECT * FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_PROPOSAL WHERE STATUS = COALESCE(:STATUS, STATUS) ORDER BY CREATED_AT DESC LIMIT 30));
END;
$$;

CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_OPS.TOOL_GET_SIMILAR_EPISODES(TEXT VARCHAR, N NUMBER DEFAULT 5)
RETURNS VARIANT LANGUAGE SQL COMMENT = 'The N past episodes and verdicts most similar to TEXT (cosine similarity on embeddings), with how they turned out.'
EXECUTE AS OWNER
AS
$$
BEGIN
    RETURN (WITH q AS (SELECT SNOWFLAKE.CORTEX.EMBED_TEXT_768('snowflake-arctic-embed-m-v1.5', LEFT(:TEXT, 2000)) AS v)
            SELECT COALESCE(ARRAY_AGG(OBJECT_CONSTRUCT('when', CREATED_AT::DATE, 'kind', KIND, 'agent', AGENT_NAME, 'outcome', OUTCOME, 'note', OWNER_NOTE,
                                   'seen', LEFT(SUMMARY, 300), 'said', LEFT(DIAGNOSIS, 400), 'similarity', ROUND(sim, 3))) WITHIN GROUP (ORDER BY sim DESC), ARRAY_CONSTRUCT())
            FROM (SELECT m.*, VECTOR_COSINE_SIMILARITY(m.EMBEDDING, q.v) AS sim
                  FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_AGENT_MEMORY m, q
                  WHERE m.KIND IN ('episode', 'verdict') AND NOT m.RETIRED AND m.EMBEDDING IS NOT NULL
                  ORDER BY sim DESC LIMIT 5));
END;
$$;

-- PROD ONLY ------------------------------------------------------------------
GRANT OWNERSHIP ON ALL TABLES IN SCHEMA GROCERYDBTPROJECT.GROCERY_OPS TO ROLE GROCERY_OPS_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL VIEWS IN SCHEMA GROCERYDBTPROJECT.GROCERY_OPS TO ROLE GROCERY_OPS_ROLE COPY CURRENT GRANTS;
GRANT OWNERSHIP ON ALL PROCEDURES IN SCHEMA GROCERYDBTPROJECT.GROCERY_OPS TO ROLE GROCERY_OPS_ROLE COPY CURRENT GRANTS;
