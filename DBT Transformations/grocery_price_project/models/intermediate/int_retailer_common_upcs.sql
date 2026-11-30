-- target_lag='downstream' (2026-11-17): refresh only when a mart that depends on this table refreshes,
-- so the whole chain wakes COMPUTE_WH once per mart cycle instead of on its own 24 h clock.
-- Freshness is unchanged: the marts keep their 24-hour lag. Only tables with a dynamic-table
-- consumer may use this; int_kroger_unpriced_history has none and keeps '24 hours'.
{{ config(
    materialized='dynamic_table',
    target_lag='downstream',
    snowflake_warehouse='COMPUTE_WH',
    refresh_mode='FULL',
    schema='intermediate_common'
) }}

-- Dynamic table, not a view: the agent marts are dynamic tables, and
-- Snowflake won't let a dynamic table read a view built on other dynamic
-- tables (error 002727). Reads by the UPC scripts are unaffected.

-- One row per GTIN carried by both Kroger and Walmart (ontology: Shared
-- Product). Since 2026-11-30 the match is on GTIN_14 from
-- int_retailer_product_identity, where both retailers' codes are verified
-- against their check digit, instead of the earlier string-prefix trick.
-- UPC_A is the 12-digit UPC-A form of the same GTIN. LOOKUP_PRIORITY orders
-- products for external detail lookups: priced at both retailers first, then a
-- round-robin across Walmart common categories so picks aren't one category.

with identity as (

    select *
    from {{ ref('int_retailer_product_identity') }}
    where GTIN_14 is not null

),

walmart_latest as (

    select
        ITEM_ID,
        NAME,
        BRAND_NAME

    from {{ ref('stg_walmart_product_catalog') }}
    qualify row_number() over (
        partition by ITEM_ID
        order by COLLECTED_AT desc, INGESTED_FILENAME desc
    ) = 1

),

walmart_priced as (

    select distinct ITEM_ID
    from {{ ref('int_walmart_price_history') }}
    where IS_CURRENT

),

walmart as (

    select
        i.GTIN_14,
        right(i.GTIN_14, 12) as UPC_A,
        w.ITEM_ID as WALMART_ITEM_ID,
        w.NAME as WALMART_NAME,
        w.BRAND_NAME as WALMART_BRAND,
        wp.ITEM_ID is not null as HAS_WALMART_PRICE,
        i.GTIN_SOURCE as WALMART_GTIN_SOURCE

    from identity i
    join walmart_latest w
        on w.ITEM_ID = i.PRODUCT_ID
    left join walmart_priced wp
        on wp.ITEM_ID = w.ITEM_ID
    where i.RETAILER = 'walmart'
    -- several Walmart items can share a GTIN: prefer a priced, still-listed one
    qualify row_number() over (
        partition by i.GTIN_14
        order by (wp.ITEM_ID is not null) desc, (i.GTIN_SOURCE = 'walmart_upc') desc, w.ITEM_ID
    ) = 1

),

kroger_priced as (

    select distinct PRODUCT_ID
    from {{ ref('int_kroger_price_history') }}
    where IS_CURRENT

),

kroger as (

    select
        i.GTIN_14,
        k.PRODUCT_ID,
        k.BRAND,
        k.DESCRIPTION

    from identity i
    join {{ ref('int_kroger_product_catalog_current') }} k
        on k.PRODUCT_ID = i.PRODUCT_ID
    where i.RETAILER = 'kroger'

),

categories as (

    select
        RETAILER,
        PRODUCT_ID,
        array_agg(distinct COMMON_CATEGORY) within group (order by COMMON_CATEGORY) as COMMON_CATEGORIES

    from {{ ref('int_retailer_product_categories') }}
    where CROSSWALK_STATUS = 'mapped'
    group by RETAILER, PRODUCT_ID

),

matched as (

    select
        w.GTIN_14,
        w.UPC_A,
        right(w.GTIN_14, 13) as EAN_13,
        k.PRODUCT_ID as KROGER_PRODUCT_ID,
        w.WALMART_ITEM_ID,
        k.BRAND as KROGER_BRAND,
        k.DESCRIPTION as KROGER_DESCRIPTION,
        w.WALMART_BRAND,
        w.WALMART_NAME,
        kc.COMMON_CATEGORIES as KROGER_COMMON_CATEGORIES,
        wc.COMMON_CATEGORIES[0]::varchar as WALMART_COMMON_CATEGORY,
        coalesce(arrays_overlap(kc.COMMON_CATEGORIES, wc.COMMON_CATEGORIES), false) as IS_SAME_COMMON_CATEGORY,
        kp.PRODUCT_ID is not null as HAS_KROGER_PRICE,
        w.HAS_WALMART_PRICE,
        w.WALMART_GTIN_SOURCE = 'walmart_upc_delisted' as IS_WALMART_DELISTED

    from walmart w
    join kroger k
        on k.GTIN_14 = w.GTIN_14
    left join kroger_priced kp
        on kp.PRODUCT_ID = k.PRODUCT_ID
    left join categories kc
        on kc.RETAILER = 'kroger'
        and kc.PRODUCT_ID = k.PRODUCT_ID
    left join categories wc
        on wc.RETAILER = 'walmart'
        and wc.PRODUCT_ID = w.WALMART_ITEM_ID

),

ranked as (

    select
        *,
        row_number() over (
            partition by coalesce(WALMART_COMMON_CATEGORY, 'unmapped')
            order by (HAS_KROGER_PRICE and HAS_WALMART_PRICE) desc, IS_SAME_COMMON_CATEGORY desc, GTIN_14
        ) as CATEGORY_RANK

    from matched

)

select
    *,
    row_number() over (
        order by
            (HAS_KROGER_PRICE and HAS_WALMART_PRICE) desc,
            IS_WALMART_DELISTED,
            CATEGORY_RANK,
            IS_SAME_COMMON_CATEGORY desc,
            GTIN_14
    ) as LOOKUP_PRIORITY

from ranked
