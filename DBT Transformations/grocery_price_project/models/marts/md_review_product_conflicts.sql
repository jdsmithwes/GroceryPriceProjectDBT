{{ config(materialized='view') }}

-- Master data stewardship queue (Agent/MASTER_DATA.md): shared products
-- (same GTIN at both retailers) whose two listings disagree on brand or
-- category. A brand conflict usually means a missing brand_alias row; a
-- category conflict is evidence for refining retailer_category_crosswalk.
-- The golden record already picked a value (Kroger's); this view shows what
-- it overrode.

select
    MASTER_PRODUCT_ID,
    GTIN_14,
    MASTER_PRODUCT_NAME,
    case
        when BRAND_CONFLICT and CATEGORY_CONFLICT then 'brand and category'
        when BRAND_CONFLICT then 'brand'
        else 'category'
    end as CONFLICT,
    KROGER_BRAND_ID,
    WALMART_BRAND_ID,
    KROGER_CATEGORY,
    WALMART_CATEGORY,
    KROGER_PRODUCT_NAME,
    WALMART_PRODUCT_NAME

from {{ ref('dim_product_master') }}
where BRAND_CONFLICT or CATEGORY_CONFLICT
order by CONFLICT, MASTER_PRODUCT_NAME
