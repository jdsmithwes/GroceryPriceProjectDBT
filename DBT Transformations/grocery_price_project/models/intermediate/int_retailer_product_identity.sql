{{ config(materialized='view', schema='intermediate_common') }}

-- Master data: one row per retailer listing with its governed identities
-- (Agent/MASTER_DATA.md, 2026-11-30). Every model that needs a GTIN or a
-- BRAND_ID reads it from here, so the rules live in one place:
--
--   GTIN_14   GS1 identity of the physical item. Kroger's PRODUCT_ID is the
--             GTIN body without its check digit (13 digits, zero-padded), so the
--             check digit is computed and appended. Walmart's UPC is a 12-digit
--             UPC-A with its check digit; delisted items carry the same code
--             behind a 'deleted_' prefix. Null when the code is missing or its
--             check digit does not verify.
--   BRAND_KEY brand text normalised by the brand_key macro (upper-case
--             alphanumerics, accents folded, mojibake repaired).
--   BRAND_ID  BRAND_KEY after brand_alias: an alias row redirects a key to
--             another brand, or to no brand at all when its BRAND_ID is blank
--             (Walmart's 'Unbranded' placeholder).
--
-- A view over views (int_kroger_product_catalog_current, the Walmart staging
-- view, two seeds), so the dynamic-table marts may read it.

with kroger as (

    select
        'kroger' as RETAILER,
        PRODUCT_ID,
        PRODUCT_ID as SOURCE_CODE,
        BRAND as BRAND_RAW

    from {{ ref('int_kroger_product_catalog_current') }}

),

walmart as (

    select
        'walmart' as RETAILER,
        ITEM_ID as PRODUCT_ID,
        UPC as SOURCE_CODE,
        BRAND_NAME as BRAND_RAW

    from {{ ref('stg_walmart_product_catalog') }}
    qualify row_number() over (
        partition by ITEM_ID
        order by COLLECTED_AT desc, INGESTED_FILENAME desc
    ) = 1

),

listings as (

    select * from kroger
    union all
    select * from walmart

),

identified as (

    select
        RETAILER,
        PRODUCT_ID,
        RETAILER || ':' || PRODUCT_ID as PRODUCT_KEY,
        SOURCE_CODE,
        case
            when RETAILER = 'kroger' then {{ gtin_14_from_body('SOURCE_CODE') }}
            when RETAILER = 'walmart' then {{ gtin_14_from_code("regexp_substr(SOURCE_CODE, '[0-9]{12,14}$')") }}
        end as GTIN_14,
        case
            when RETAILER = 'kroger' then 'kroger_product_id'
            when RETAILER = 'walmart' and startswith(SOURCE_CODE, 'deleted_') then 'walmart_upc_delisted'
            when RETAILER = 'walmart' then 'walmart_upc'
        end as GTIN_SOURCE_CANDIDATE,
        BRAND_RAW,
        {{ brand_key('BRAND_RAW') }} as BRAND_KEY

    from listings

),

alias as (

    select
        ALIAS_KEY,
        nullif(trim(BRAND_ID), '') as BRAND_ID

    from {{ ref('brand_alias') }}

)

select
    i.RETAILER,
    i.PRODUCT_ID,
    i.PRODUCT_KEY,
    i.SOURCE_CODE,
    i.GTIN_14,
    iff(i.GTIN_14 is not null, i.GTIN_SOURCE_CANDIDATE, null) as GTIN_SOURCE,
    i.SOURCE_CODE is not null and i.GTIN_14 is null as HAS_INVALID_CODE,
    coalesce('gtin:' || i.GTIN_14, i.PRODUCT_KEY) as MASTER_PRODUCT_ID,
    i.BRAND_RAW,
    i.BRAND_KEY,
    iff(a.ALIAS_KEY is not null, a.BRAND_ID, i.BRAND_KEY) as BRAND_ID

from identified i
left join alias a
    on a.ALIAS_KEY = i.BRAND_KEY
