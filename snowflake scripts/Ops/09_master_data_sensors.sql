-- Ops layer: master data stewardship sensors (phase 2, 2026-11-30).
-- Register: Agent/MASTER_DATA.md. The three md_review_* views in GROCERY_MARTS
-- are the stewardship queue; nothing watched them. These sensors put the queue
-- sizes into the daily quality run, so the owner hears about an unmapped
-- category label or a pile of uncurated brands in the morning email and the
-- Sunday digest, with the seed to edit named in the runbook.
--
-- Run as ACCOUNTADMIN after 01 (tables, role), 02 (sensor runner) and 08
-- (proposals; seed_row kind). Sandbox variant:
--   sed -E 's/GROCERY_OPS([^_A-Za-z0-9]|$)/GROCERY_DEV_OPS\1/g; s/GROCERY_OPS_WH/COMPUTE_WH/g'
-- (the sandbox sensors read the prod review views; they are read-only).

USE ROLE ACCOUNTADMIN;

-- The review views were created after the ALL VIEWS grant in 01.
GRANT SELECT ON VIEW GROCERYDBTPROJECT.GROCERY_MARTS.DBT_MD_REVIEW_BRANDS TO ROLE GROCERY_OPS_ROLE;
GRANT SELECT ON VIEW GROCERYDBTPROJECT.GROCERY_MARTS.DBT_MD_REVIEW_CATEGORIES TO ROLE GROCERY_OPS_ROLE;
GRANT SELECT ON VIEW GROCERYDBTPROJECT.GROCERY_MARTS.DBT_MD_REVIEW_PRODUCT_CONFLICTS TO ROLE GROCERY_OPS_ROLE;

------------------------------------------------------------------------------
-- SLO, checks, runbook
------------------------------------------------------------------------------
MERGE INTO GROCERYDBTPROJECT.GROCERY_OPS.SLO t
USING (SELECT * FROM VALUES
    ('master_data', 'Master data stays curated: no unmapped category label, uncurated brands with 10+ listings reviewed within a month, conflicts on shared products not growing', 'queue reviewed monthly', 28)
) s (SLO_NAME, DESCRIPTION, TARGET, WINDOW_DAYS)
ON t.SLO_NAME = s.SLO_NAME
WHEN NOT MATCHED THEN INSERT (SLO_NAME, DESCRIPTION, TARGET, WINDOW_DAYS) VALUES (s.SLO_NAME, s.DESCRIPTION, s.TARGET, s.WINDOW_DAYS);

MERGE INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_CHECK t
USING (SELECT * FROM VALUES
    ('md_brands_uncurated',   'quality', 'V_CHECK_MD_BRANDS',     5,  20, 168, 'master_data', 'md_brands',     'Uncurated brands with 10 or more listings (md_review_brands)'),
    ('md_categories_unmapped','quality', 'V_CHECK_MD_CATEGORIES', 1,   5, 168, 'master_data', 'md_categories', 'Retailer category labels missing from retailer_category_crosswalk (md_review_categories)'),
    ('md_product_conflicts',  'quality', 'V_CHECK_MD_CONFLICTS',  200, 400, 168, 'master_data', 'md_conflicts',  'Shared products whose two listings disagree on brand family or category (md_review_product_conflicts)')
) s (CHECK_NAME, DOMAIN, VIEW_NAME, WARN_THRESHOLD, CRIT_THRESHOLD, SUPPRESS_HOURS, SLO_NAME, RUNBOOK_TOPIC, DESCRIPTION)
ON t.CHECK_NAME = s.CHECK_NAME
WHEN MATCHED THEN UPDATE SET DESCRIPTION = s.DESCRIPTION, VIEW_NAME = s.VIEW_NAME, RUNBOOK_TOPIC = s.RUNBOOK_TOPIC, SLO_NAME = s.SLO_NAME
WHEN NOT MATCHED THEN INSERT (CHECK_NAME, DOMAIN, VIEW_NAME, WARN_THRESHOLD, CRIT_THRESHOLD, SUPPRESS_HOURS, SLO_NAME, RUNBOOK_TOPIC, DESCRIPTION)
    VALUES (s.CHECK_NAME, s.DOMAIN, s.VIEW_NAME, s.WARN_THRESHOLD, s.CRIT_THRESHOLD, s.SUPPRESS_HOURS, s.SLO_NAME, s.RUNBOOK_TOPIC, s.DESCRIPTION);

MERGE INTO GROCERYDBTPROJECT.GROCERY_OPS.OPS_RUNBOOK t
USING (SELECT * FROM VALUES
    ('md_brands', 'md_brands_uncurated at WARN or CRIT: several brands with 10+ listings have no curated name (CURATION_STATUS = auto in dim_brand)',
     'New brands arrived with the weekly catalogs, or a catalog changed its spelling so an existing brand split into a new key.',
     'Query GROCERY_MARTS.DBT_MD_REVIEW_BRANDS (largest first). For each: add a row to seeds/brand_master.csv (BRAND_ID, canonical name) or, if it is a spelling of an existing brand, a redirect in seeds/brand_alias.csv. Build in the sandbox, PR, then dbtg seed in prod; dim_brand and dim_product pick it up on their next refresh. An agent may file a seed_row proposal with the exact CSV line.',
     'human', 'Agent/MASTER_DATA.md'),
    ('md_categories', 'md_categories_unmapped at WARN or CRIT: a retailer category label is not in the crosswalk, so its products have no common category and drop out of IS_GROCERY / IS_FOOD',
     'Kroger or Walmart introduced or renamed a category (Walmart "Shop All ..." merchandising buckets, Kroger seasonal departments).',
     'Query GROCERY_MARTS.DBT_MD_REVIEW_CATEGORIES. Add the label to seeds/retailer_category_crosswalk.csv with its COMMON_CATEGORY, or a blank COMMON_CATEGORY to exclude it on purpose. Sandbox, PR, dbtg seed in prod.',
     'human', 'Agent/MASTER_DATA.md'),
    ('md_conflicts', 'md_product_conflicts above threshold: more shared products (same GTIN) whose Kroger and Walmart listings disagree on brand family or category',
     'A brand missing its parent in brand_master (the two retailers name parent and sub-brand), or Walmart category labels mapped to a different common category than Kroger uses for the same items (its Pantry subcategories mix what Kroger splits).',
     'Query GROCERY_MARTS.DBT_MD_REVIEW_PRODUCT_CONFLICTS grouped by CONFLICT and the two brand / category pairs. Brand: add PARENT_BRAND_ID or an alias in the brand seeds. Category: only change the crosswalk when every product under that Walmart subcategory moves with it; otherwise leave it, the golden record already keeps Kroger''s category.',
     'human', 'Agent/MASTER_DATA.md')
) s (TOPIC, SYMPTOM, KNOWN_CAUSE, FIX, ACTION_NAME, SOURCE_DOC)
ON t.TOPIC = s.TOPIC
WHEN MATCHED THEN UPDATE SET SYMPTOM = s.SYMPTOM, KNOWN_CAUSE = s.KNOWN_CAUSE, FIX = s.FIX, SOURCE_DOC = s.SOURCE_DOC
WHEN NOT MATCHED THEN INSERT (TOPIC, SYMPTOM, KNOWN_CAUSE, FIX, ACTION_NAME, SOURCE_DOC) VALUES (s.TOPIC, s.SYMPTOM, s.KNOWN_CAUSE, s.FIX, s.ACTION_NAME, s.SOURCE_DOC);

------------------------------------------------------------------------------
-- Sensor views (columns as SP_RUN_SENSORS expects: CHECK_NAME, SUBJECT,
-- PERIOD_KEY, PERIOD_TS, METRIC_VALUE, OBSERVED, EXPECTED, SEVERITY, MESSAGE)
------------------------------------------------------------------------------
CREATE OR REPLACE VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_CHECK_MD_BRANDS AS
WITH q AS (
    SELECT COUNT_IF(PRODUCT_COUNT >= 10) AS big, COUNT(*) AS total, SUM(PRODUCT_COUNT) AS listings,
           ARRAY_AGG(BRAND_NAME) WITHIN GROUP (ORDER BY PRODUCT_COUNT DESC) AS names
    FROM (SELECT BRAND_NAME, PRODUCT_COUNT FROM GROCERYDBTPROJECT.GROCERY_MARTS.DBT_MD_REVIEW_BRANDS ORDER BY PRODUCT_COUNT DESC LIMIT 5) l
    CROSS JOIN (SELECT 1) x
), t AS (
    SELECT COUNT_IF(PRODUCT_COUNT >= 10) AS big, COUNT(*) AS total, SUM(PRODUCT_COUNT) AS listings
    FROM GROCERYDBTPROJECT.GROCERY_MARTS.DBT_MD_REVIEW_BRANDS
), c AS (SELECT * FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_CHECK WHERE CHECK_NAME = 'md_brands_uncurated')
SELECT 'md_brands_uncurated' AS CHECK_NAME, 'brand_master' AS SUBJECT, CURRENT_DATE()::VARCHAR AS PERIOD_KEY, CURRENT_TIMESTAMP() AS PERIOD_TS,
       t.big AS METRIC_VALUE,
       OBJECT_CONSTRUCT('uncurated_brands_10_plus', t.big, 'uncurated_brands', t.total, 'listings_on_uncurated', t.listings, 'largest', q.names) AS OBSERVED,
       OBJECT_CONSTRUCT('max_warn', c.WARN_THRESHOLD, 'max_crit', c.CRIT_THRESHOLD) AS EXPECTED,
       CASE WHEN t.big >= c.CRIT_THRESHOLD THEN 'CRIT' WHEN t.big >= c.WARN_THRESHOLD THEN 'WARN' ELSE 'OK' END AS SEVERITY,
       t.big || ' uncurated brands with 10+ listings (' || t.total || ' uncurated in all, ' || t.listings || ' listings); largest: ' || ARRAY_TO_STRING(q.names, ', ') AS MESSAGE
FROM t, q, c;

CREATE OR REPLACE VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_CHECK_MD_CATEGORIES AS
WITH t AS (
    SELECT COUNT(*) AS labels, COALESCE(SUM(PRODUCTS), 0) AS products,
           ARRAY_AGG(RETAILER || ': ' || SOURCE_CATEGORY || COALESCE(' / ' || SOURCE_SUBCATEGORY, '')) WITHIN GROUP (ORDER BY PRODUCTS DESC) AS labels_list
    FROM GROCERYDBTPROJECT.GROCERY_MARTS.DBT_MD_REVIEW_CATEGORIES
), c AS (SELECT * FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_CHECK WHERE CHECK_NAME = 'md_categories_unmapped')
SELECT 'md_categories_unmapped' AS CHECK_NAME, 'retailer_category_crosswalk' AS SUBJECT, CURRENT_DATE()::VARCHAR AS PERIOD_KEY, CURRENT_TIMESTAMP() AS PERIOD_TS,
       t.labels AS METRIC_VALUE,
       OBJECT_CONSTRUCT('unmapped_labels', t.labels, 'products_affected', t.products, 'labels', t.labels_list) AS OBSERVED,
       OBJECT_CONSTRUCT('max_warn', c.WARN_THRESHOLD, 'max_crit', c.CRIT_THRESHOLD) AS EXPECTED,
       CASE WHEN t.labels >= c.CRIT_THRESHOLD THEN 'CRIT' WHEN t.labels >= c.WARN_THRESHOLD THEN 'WARN' ELSE 'OK' END AS SEVERITY,
       IFF(t.labels = 0, 'every retailer category label is in the crosswalk',
           t.labels || ' category labels not in the crosswalk (' || t.products || ' products without a common category): ' || ARRAY_TO_STRING(t.labels_list, '; ')) AS MESSAGE
FROM t, c;

CREATE OR REPLACE VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_CHECK_MD_CONFLICTS AS
WITH t AS (
    SELECT COUNT(*) AS conflicts, COUNT_IF(CONFLICT LIKE 'brand%') AS brand_conflicts, COUNT_IF(CONFLICT LIKE '%category') AS category_conflicts
    FROM GROCERYDBTPROJECT.GROCERY_MARTS.DBT_MD_REVIEW_PRODUCT_CONFLICTS
), c AS (SELECT * FROM GROCERYDBTPROJECT.GROCERY_OPS.OPS_CHECK WHERE CHECK_NAME = 'md_product_conflicts')
SELECT 'md_product_conflicts' AS CHECK_NAME, 'dim_product_master' AS SUBJECT, CURRENT_DATE()::VARCHAR AS PERIOD_KEY, CURRENT_TIMESTAMP() AS PERIOD_TS,
       t.conflicts AS METRIC_VALUE,
       OBJECT_CONSTRUCT('conflicts', t.conflicts, 'brand_family_conflicts', t.brand_conflicts, 'category_conflicts', t.category_conflicts) AS OBSERVED,
       OBJECT_CONSTRUCT('max_warn', c.WARN_THRESHOLD, 'max_crit', c.CRIT_THRESHOLD) AS EXPECTED,
       CASE WHEN t.conflicts >= c.CRIT_THRESHOLD THEN 'CRIT' WHEN t.conflicts >= c.WARN_THRESHOLD THEN 'WARN' ELSE 'OK' END AS SEVERITY,
       t.conflicts || ' shared products with a brand-family (' || t.brand_conflicts || ') or category (' || t.category_conflicts || ') disagreement between the two listings' AS MESSAGE
FROM t, c;

GRANT SELECT ON VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_CHECK_MD_BRANDS TO ROLE GROCERY_OPS_ROLE;
GRANT SELECT ON VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_CHECK_MD_CATEGORIES TO ROLE GROCERY_OPS_ROLE;
GRANT SELECT ON VIEW GROCERYDBTPROJECT.GROCERY_OPS.V_CHECK_MD_CONFLICTS TO ROLE GROCERY_OPS_ROLE;
