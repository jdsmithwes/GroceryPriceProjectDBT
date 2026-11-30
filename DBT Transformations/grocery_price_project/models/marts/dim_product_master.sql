{{ config(
    materialized='dynamic_table',
    target_lag='24 hours',
    snowflake_warehouse='COMPUTE_WH',
    refresh_mode='FULL'
) }}

-- target_lag is a real clock, not 'downstream': only views and the semantic
-- view read this table, and a downstream-lag dynamic table with no
-- dynamic-table consumer never refreshes.
--
-- Product master (Agent/MASTER_DATA.md): one row per physical item across
-- retailers, keyed by MASTER_PRODUCT_ID ('gtin:' + GTIN_14 when the listing
-- has a verified GTIN, else the listing's own PRODUCT_KEY). dim_product stays
-- the listing-grain table the price marts join to; this is the golden record
-- above it. Survivorship, in order:
--   name      upcdatabase.org title (97 items) -> Kroger description -> Walmart name
--   brand     Kroger listing's BRAND_ID -> Walmart's; BRAND_CONFLICT when the two
--             listings' brand FAMILIES differ (phase 2: Kroger 'Coca-Cola' and
--             Walmart 'Diet Coke' share a family and no longer conflict);
--             IS_SUB_BRAND_DIFFERENCE marks same family, different sub-brand
--   category  Kroger primary common category -> Walmart's; CATEGORY_CONFLICT when both exist and differ
--   size      the listing with PARSE_CONFIDENCE 'high', Kroger first; else Kroger, else Walmart
-- Conflicts are the stewardship queue md_review_product_conflicts.

with listings as (

    select
        MASTER_PRODUCT_ID,
        GTIN_14,
        RETAILER,
        PRODUCT_KEY,
        PRODUCT_NAME,
        BRAND_ID,
        BRAND,
        BRAND_FAMILY_ID,
        PRIMARY_COMMON_CATEGORY,
        IS_GROCERY,
        IS_FOOD,
        PACKAGE_QUANTITY,
        UNIT_BASIS,
        PARSE_CONFIDENCE,
        DATA_AS_OF

    from {{ ref('dim_product') }}

),

upcdb as (

    select
        lpad(UPC, 14, '0') as GTIN_14,
        TITLE,
        BRAND as UPCDB_BRAND

    from {{ ref('stg_upcdatabase_product_details') }}
    where LOOKUP_STATUS = 'found'
      and regexp_like(UPC, '^[0-9]{12,14}$')
      and TITLE is not null
    qualify row_number() over (partition by lpad(UPC, 14, '0') order by COLLECTED_AT desc) = 1

),

size_source as (

    select
        MASTER_PRODUCT_ID,
        PACKAGE_QUANTITY,
        UNIT_BASIS,
        PARSE_CONFIDENCE,
        PRODUCT_KEY as SIZE_SOURCE_PRODUCT_KEY

    from listings
    qualify row_number() over (
        partition by MASTER_PRODUCT_ID
        order by (PARSE_CONFIDENCE = 'high') desc, (RETAILER = 'kroger') desc, PRODUCT_KEY
    ) = 1

),

rolled as (

    select
        MASTER_PRODUCT_ID,
        max(GTIN_14) as GTIN_14,
        count(distinct RETAILER) as RETAILER_COUNT,
        max(iff(RETAILER = 'kroger', PRODUCT_KEY, null)) as KROGER_PRODUCT_KEY,
        max(iff(RETAILER = 'walmart', PRODUCT_KEY, null)) as WALMART_PRODUCT_KEY,
        max(iff(RETAILER = 'kroger', PRODUCT_NAME, null)) as KROGER_PRODUCT_NAME,
        max(iff(RETAILER = 'walmart', PRODUCT_NAME, null)) as WALMART_PRODUCT_NAME,
        max(iff(RETAILER = 'kroger', BRAND_ID, null)) as KROGER_BRAND_ID,
        max(iff(RETAILER = 'walmart', BRAND_ID, null)) as WALMART_BRAND_ID,
        max(iff(RETAILER = 'kroger', BRAND, null)) as KROGER_BRAND,
        max(iff(RETAILER = 'walmart', BRAND, null)) as WALMART_BRAND,
        max(iff(RETAILER = 'kroger', BRAND_FAMILY_ID, null)) as KROGER_BRAND_FAMILY_ID,
        max(iff(RETAILER = 'walmart', BRAND_FAMILY_ID, null)) as WALMART_BRAND_FAMILY_ID,
        max(iff(RETAILER = 'kroger', PRIMARY_COMMON_CATEGORY, null)) as KROGER_CATEGORY,
        max(iff(RETAILER = 'walmart', PRIMARY_COMMON_CATEGORY, null)) as WALMART_CATEGORY,
        boolor_agg(IS_GROCERY) as IS_GROCERY,
        boolor_agg(IS_FOOD) as IS_FOOD,
        max(DATA_AS_OF) as DATA_AS_OF

    from listings
    group by MASTER_PRODUCT_ID

)

select
    r.MASTER_PRODUCT_ID,
    r.GTIN_14,
    coalesce(u.TITLE, r.KROGER_PRODUCT_NAME, r.WALMART_PRODUCT_NAME) as MASTER_PRODUCT_NAME,
    case
        when u.TITLE is not null then 'upcdatabase'
        when r.KROGER_PRODUCT_NAME is not null then 'kroger'
        else 'walmart'
    end as NAME_SOURCE,
    coalesce(r.KROGER_BRAND_ID, r.WALMART_BRAND_ID) as BRAND_ID,
    coalesce(r.KROGER_BRAND, r.WALMART_BRAND) as BRAND_NAME,
    coalesce(r.KROGER_BRAND_FAMILY_ID, r.WALMART_BRAND_FAMILY_ID) as BRAND_FAMILY_ID,
    r.KROGER_BRAND_FAMILY_ID is not null and r.WALMART_BRAND_FAMILY_ID is not null
        and r.KROGER_BRAND_FAMILY_ID <> r.WALMART_BRAND_FAMILY_ID as BRAND_CONFLICT,
    r.KROGER_BRAND_ID is not null and r.WALMART_BRAND_ID is not null
        and r.KROGER_BRAND_ID <> r.WALMART_BRAND_ID
        and r.KROGER_BRAND_FAMILY_ID = r.WALMART_BRAND_FAMILY_ID as IS_SUB_BRAND_DIFFERENCE,
    coalesce(r.KROGER_CATEGORY, r.WALMART_CATEGORY) as PRIMARY_COMMON_CATEGORY,
    r.KROGER_CATEGORY is not null and r.WALMART_CATEGORY is not null
        and r.KROGER_CATEGORY <> r.WALMART_CATEGORY as CATEGORY_CONFLICT,
    r.IS_GROCERY,
    r.IS_FOOD,
    s.PACKAGE_QUANTITY,
    s.UNIT_BASIS,
    s.PARSE_CONFIDENCE,
    s.SIZE_SOURCE_PRODUCT_KEY,
    r.RETAILER_COUNT,
    r.RETAILER_COUNT = 2 as IS_AT_BOTH_RETAILERS,
    r.KROGER_PRODUCT_KEY,
    r.WALMART_PRODUCT_KEY,
    r.KROGER_PRODUCT_NAME,
    r.WALMART_PRODUCT_NAME,
    r.KROGER_BRAND_ID,
    r.WALMART_BRAND_ID,
    r.KROGER_CATEGORY,
    r.WALMART_CATEGORY,
    u.TITLE is not null as HAS_UPCDB_RECORD,
    r.DATA_AS_OF

from rolled r
left join size_source s
    on s.MASTER_PRODUCT_ID = r.MASTER_PRODUCT_ID
left join upcdb u
    on u.GTIN_14 = r.GTIN_14
