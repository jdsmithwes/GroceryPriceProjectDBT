{{ config(
    materialized='dynamic_table',
    target_lag='downstream',
    snowflake_warehouse='COMPUTE_WH',
    refresh_mode='FULL'
) }}

-- Brand master (ontology: Brand; Agent/MASTER_DATA.md). One row per BRAND_ID:
-- the curated rows of the brand_master seed (store brands with owner and tier,
-- brands sold at both retailers, brands the catalogs spell several ways) plus
-- every brand key the catalogs carry that is not curated yet, with
-- CURATION_STATUS = 'auto' and the most common catalog spelling as its name.
-- dim_product joins here, so every product has a BRAND_ID that exists in this
-- table and the semantic view groups by one canonical BRAND_NAME.
--
-- Hierarchy (phase 2): PARENT_BRAND_ID from the seed links a sub-brand to its
-- parent (Diet Coke -> Coca-Cola); BRAND_FAMILY_ID is the top of the chain
-- (two levels at most), itself for a top-level brand. Compare brands across
-- retailers by family: Kroger lists the parent where Walmart lists the
-- sub-brand.
--
-- Auto rows are the stewardship queue (md_review_brands): curate a brand by
-- adding it to brand_master.csv, or fold a spelling into another brand with
-- brand_alias.csv. Rows with PRODUCT_COUNT = 0 are curated brands no longer in
-- the catalogs.

with identity as (

    select
        RETAILER,
        BRAND_RAW,
        BRAND_ID

    from {{ ref('int_retailer_product_identity') }}
    where BRAND_ID is not null

),

usage as (

    select
        BRAND_ID,
        count(*) as PRODUCT_COUNT,
        count_if(RETAILER = 'kroger') as KROGER_PRODUCTS,
        count_if(RETAILER = 'walmart') as WALMART_PRODUCTS,
        array_agg(distinct BRAND_RAW) within group (order by BRAND_RAW) as SPELLINGS

    from identity
    group by BRAND_ID

),

spelling_mode as (

    -- Most common catalog spelling, preferring mixed case over ALL CAPS or lower.
    select
        BRAND_ID,
        BRAND_RAW,
        count(*) as N

    from identity
    group by BRAND_ID, BRAND_RAW
    qualify row_number() over (
        partition by BRAND_ID
        order by (BRAND_RAW <> upper(BRAND_RAW) and BRAND_RAW <> lower(BRAND_RAW)) desc, N desc, BRAND_RAW
    ) = 1

),

master as (

    select
        BRAND_ID,
        BRAND_NAME,
        nullif(trim(OWNER_RETAILER), '') as OWNER_RETAILER,
        nullif(trim(STORE_BRAND_TIER), '') as STORE_BRAND_TIER,
        nullif(trim(PARENT_BRAND_ID), '') as PARENT_BRAND_ID,
        NOTE

    from {{ ref('brand_master') }}

),

brands as (

    select
        coalesce(m.BRAND_ID, u.BRAND_ID) as BRAND_ID,
        coalesce(m.BRAND_NAME, s.BRAND_RAW) as BRAND_NAME,
        m.OWNER_RETAILER,
        m.OWNER_RETAILER is not null as IS_STORE_BRAND,
        m.STORE_BRAND_TIER,
        m.PARENT_BRAND_ID,
        iff(m.BRAND_ID is not null, 'curated', 'auto') as CURATION_STATUS,
        coalesce(u.PRODUCT_COUNT, 0) as PRODUCT_COUNT,
        coalesce(u.KROGER_PRODUCTS, 0) as KROGER_PRODUCTS,
        coalesce(u.WALMART_PRODUCTS, 0) as WALMART_PRODUCTS,
        u.KROGER_PRODUCTS > 0 and u.WALMART_PRODUCTS > 0 as IS_AT_BOTH_RETAILERS,
        coalesce(u.SPELLINGS, array_construct()) as SPELLINGS,
        m.NOTE

    from master m
    full outer join usage u
        on u.BRAND_ID = m.BRAND_ID
    left join spelling_mode s
        on s.BRAND_ID = coalesce(m.BRAND_ID, u.BRAND_ID)

)

select
    b.BRAND_ID,
    b.BRAND_NAME,
    b.OWNER_RETAILER,
    b.IS_STORE_BRAND,
    b.STORE_BRAND_TIER,
    b.PARENT_BRAND_ID,
    p.BRAND_NAME as PARENT_BRAND_NAME,
    coalesce(gp.BRAND_ID, p.BRAND_ID, b.BRAND_ID) as BRAND_FAMILY_ID,
    coalesce(gp.BRAND_NAME, p.BRAND_NAME, b.BRAND_NAME) as BRAND_FAMILY_NAME,
    b.PARENT_BRAND_ID is not null as IS_SUB_BRAND,
    b.CURATION_STATUS,
    b.PRODUCT_COUNT,
    b.KROGER_PRODUCTS,
    b.WALMART_PRODUCTS,
    b.IS_AT_BOTH_RETAILERS,
    b.SPELLINGS,
    b.NOTE

from brands b
left join brands p
    on p.BRAND_ID = b.PARENT_BRAND_ID
left join brands gp
    on gp.BRAND_ID = p.PARENT_BRAND_ID
