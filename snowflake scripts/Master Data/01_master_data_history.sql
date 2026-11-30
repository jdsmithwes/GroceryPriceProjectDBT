-- Master data history (phase 2, 2026-11-30; register: Agent/MASTER_DATA.md).
-- Slowly-changing history (type 2) of the three governed entities: the product
-- golden record (dim_product_master), brands (dim_brand) and stores (dim_store).
-- dbt snapshots would need a scheduled dbt run this project does not have, so
-- the history is kept natively: SP_SNAPSHOT_MASTER_DATA compares the current
-- attributes of every record with the open history row and closes / inserts
-- rows when they differ. It runs weekly from TASK_WEEKLY_PRICE_FORECAST
-- (Snowflake Scripts/Agent/04_search_and_basket_tool.sql) after the product
-- table refresh, and can be run by hand after a seed change.
--
-- Run as ACCOUNTADMIN. Sandbox variant (history beside the sandbox marts):
--   sed -E 's/GROCERY_MARTS\./GROCERY_DEV_MARTS./g'
--
-- Attributes recorded are the governed ones only (names, identities, brand,
-- category, size, store address); volatile counts (PRODUCT_COUNT) and
-- collection timestamps are left out so a week without a real change adds no
-- rows. A record that disappears from the current table has its open row
-- closed (VALID_TO set) and nothing else: absence is the deletion.

USE ROLE ACCOUNTADMIN;

CREATE TABLE IF NOT EXISTS GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY (
    HISTORY_ID       VARCHAR DEFAULT UUID_STRING(),
    ENTITY           VARCHAR NOT NULL COMMENT 'product | brand | store',
    RECORD_KEY       VARCHAR NOT NULL COMMENT 'MASTER_PRODUCT_ID, BRAND_ID or STORE_ID',
    ATTRIBUTES       VARIANT NOT NULL COMMENT 'Governed attributes as of VALID_FROM',
    ATTR_HASH        NUMBER NOT NULL,
    VALID_FROM       TIMESTAMP_TZ NOT NULL,
    VALID_TO         TIMESTAMP_TZ COMMENT 'Null while current',
    IS_CURRENT       BOOLEAN NOT NULL,
    CHANGE_TYPE      VARCHAR NOT NULL COMMENT 'insert (first time seen) | update (attributes changed)',
    SNAPSHOT_RUN_ID  VARCHAR NOT NULL
)
COMMENT = 'Type-2 history of the master data golden records (product, brand, store). One open row per record; closed rows keep what the record looked like and when it changed.';

CREATE TABLE IF NOT EXISTS GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_SNAPSHOT_RUN (
    RUN_ID        VARCHAR NOT NULL,
    RAN_AT        TIMESTAMP_TZ NOT NULL,
    RECORDS       NUMBER,
    INSERTED      NUMBER,
    UPDATED       NUMBER,
    CLOSED        NUMBER,
    SECONDS       NUMBER(10, 2)
)
COMMENT = 'One row per SP_SNAPSHOT_MASTER_DATA run.';

CREATE OR REPLACE PROCEDURE GROCERYDBTPROJECT.GROCERY_MARTS.SP_SNAPSHOT_MASTER_DATA()
RETURNS VARIANT
LANGUAGE SQL
COMMENT = 'Type-2 snapshot of dim_product_master, dim_brand and dim_store into MASTER_DATA_HISTORY. Idempotent: a second run with no changes writes nothing.'
EXECUTE AS OWNER
AS
$$
DECLARE
    run_id   STRING := UUID_STRING();
    t0       TIMESTAMP_TZ := CURRENT_TIMESTAMP();
    n_rec    NUMBER := 0;
    n_closed NUMBER := 0;
    n_ins    NUMBER := 0;
    n_upd    NUMBER := 0;
BEGIN
    CREATE OR REPLACE TEMPORARY TABLE md_current AS
    SELECT 'product' AS ENTITY, MASTER_PRODUCT_ID AS RECORD_KEY,
           OBJECT_CONSTRUCT_KEEP_NULL(
               'name', MASTER_PRODUCT_NAME, 'name_source', NAME_SOURCE, 'gtin_14', GTIN_14,
               'brand_id', BRAND_ID, 'brand_family_id', BRAND_FAMILY_ID,
               'category', PRIMARY_COMMON_CATEGORY, 'is_food', IS_FOOD,
               'package_quantity', PACKAGE_QUANTITY, 'unit_basis', UNIT_BASIS,
               'retailer_count', RETAILER_COUNT,
               'kroger_product_key', KROGER_PRODUCT_KEY, 'walmart_product_key', WALMART_PRODUCT_KEY) AS ATTRIBUTES
    FROM GROCERYDBTPROJECT.GROCERY_MARTS.DBT_DIM_PRODUCT_MASTER
    UNION ALL
    SELECT 'brand', BRAND_ID,
           OBJECT_CONSTRUCT_KEEP_NULL(
               'name', BRAND_NAME, 'owner_retailer', OWNER_RETAILER, 'store_brand_tier', STORE_BRAND_TIER,
               'parent_brand_id', PARENT_BRAND_ID, 'brand_family_id', BRAND_FAMILY_ID,
               'curation_status', CURATION_STATUS)
    FROM GROCERYDBTPROJECT.GROCERY_MARTS.DBT_DIM_BRAND
    UNION ALL
    SELECT 'store', STORE_ID,
           OBJECT_CONSTRUCT_KEEP_NULL(
               'name', STORE_NAME, 'chain', CHAIN, 'address', ADDRESS, 'city', CITY, 'state', STATE,
               'zip_code', ZIP_CODE, 'latitude', LATITUDE, 'longitude', LONGITUDE,
               'region', REGION, 'is_virtual_store', IS_VIRTUAL_STORE)
    FROM GROCERYDBTPROJECT.GROCERY_MARTS.DBT_DIM_STORE;

    SELECT COUNT(*) INTO :n_rec FROM md_current;

    -- 1. close open rows whose attributes changed or whose record is gone
    UPDATE GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY h
       SET VALID_TO = :t0, IS_CURRENT = FALSE
      FROM (SELECT o.ENTITY, o.RECORD_KEY
              FROM GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY o
              LEFT JOIN md_current c ON c.ENTITY = o.ENTITY AND c.RECORD_KEY = o.RECORD_KEY
             WHERE o.IS_CURRENT AND (c.RECORD_KEY IS NULL OR HASH(c.ATTRIBUTES) <> o.ATTR_HASH)) x
     WHERE h.ENTITY = x.ENTITY AND h.RECORD_KEY = x.RECORD_KEY AND h.IS_CURRENT;
    n_closed := SQLROWCOUNT;

    -- 2. open a row for every current record without an open row
    INSERT INTO GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY
        (ENTITY, RECORD_KEY, ATTRIBUTES, ATTR_HASH, VALID_FROM, VALID_TO, IS_CURRENT, CHANGE_TYPE, SNAPSHOT_RUN_ID)
    SELECT c.ENTITY, c.RECORD_KEY, c.ATTRIBUTES, HASH(c.ATTRIBUTES), :t0, NULL, TRUE,
           IFF(p.RECORD_KEY IS NULL, 'insert', 'update'), :run_id
      FROM md_current c
      LEFT JOIN (SELECT DISTINCT ENTITY, RECORD_KEY FROM GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY) p
        ON p.ENTITY = c.ENTITY AND p.RECORD_KEY = c.RECORD_KEY
     WHERE NOT EXISTS (SELECT 1 FROM GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY o
                        WHERE o.ENTITY = c.ENTITY AND o.RECORD_KEY = c.RECORD_KEY AND o.IS_CURRENT);
    SELECT COALESCE(COUNT_IF(CHANGE_TYPE = 'insert'), 0), COALESCE(COUNT_IF(CHANGE_TYPE = 'update'), 0) INTO :n_ins, :n_upd
      FROM GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY WHERE SNAPSHOT_RUN_ID = :run_id;
    n_ins := COALESCE(:n_ins, 0);
    n_upd := COALESCE(:n_upd, 0);
    n_closed := COALESCE(:n_closed, 0);

    INSERT INTO GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_SNAPSHOT_RUN (RUN_ID, RAN_AT, RECORDS, INSERTED, UPDATED, CLOSED, SECONDS)
    SELECT :run_id, :t0, :n_rec, :n_ins, :n_upd, :n_closed - :n_upd, TIMESTAMPDIFF(millisecond, :t0, CURRENT_TIMESTAMP()) / 1000.0;

    RETURN OBJECT_CONSTRUCT('run_id', :run_id, 'records', :n_rec, 'inserted', :n_ins, 'updated', :n_upd, 'deleted', :n_closed - :n_upd);
END;
$$;

-- What changed, for people: one row per closed version with what differed.
CREATE OR REPLACE VIEW GROCERYDBTPROJECT.GROCERY_MARTS.V_MASTER_DATA_CHANGES AS
WITH pairs AS (
    SELECT o.ENTITY, o.RECORD_KEY, o.VALID_TO AS CHANGED_AT, n.RECORD_KEY IS NULL AS IS_DELETED,
           o.ATTRIBUTES AS BEFORE, n.ATTRIBUTES AS AFTER
    FROM GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY o
    LEFT JOIN GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY n
      ON n.ENTITY = o.ENTITY AND n.RECORD_KEY = o.RECORD_KEY AND n.VALID_FROM = o.VALID_TO
    WHERE o.VALID_TO IS NOT NULL
)
SELECT p.ENTITY, p.RECORD_KEY, p.CHANGED_AT,
       IFF(p.IS_DELETED, 'deleted', 'updated') AS CHANGE,
       ANY_VALUE(p.BEFORE) AS BEFORE, ANY_VALUE(p.AFTER) AS AFTER,
       ARRAY_AGG(IFF(EQUAL_NULL(GET(p.BEFORE, k.KEY), GET(p.AFTER, k.KEY)), NULL, k.KEY)) WITHIN GROUP (ORDER BY k.KEY) AS CHANGED_KEYS
FROM pairs p,
LATERAL FLATTEN(INPUT => COALESCE(p.AFTER, p.BEFORE)) k
GROUP BY p.ENTITY, p.RECORD_KEY, p.CHANGED_AT, p.IS_DELETED;

GRANT SELECT ON TABLE GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_HISTORY TO ROLE GROCERY_OPS_ROLE;
GRANT SELECT ON TABLE GROCERYDBTPROJECT.GROCERY_MARTS.MASTER_DATA_SNAPSHOT_RUN TO ROLE GROCERY_OPS_ROLE;
GRANT SELECT ON VIEW GROCERYDBTPROJECT.GROCERY_MARTS.V_MASTER_DATA_CHANGES TO ROLE GROCERY_OPS_ROLE;
