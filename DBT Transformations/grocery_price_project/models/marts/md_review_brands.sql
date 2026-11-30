{{ config(materialized='view') }}

-- Master data stewardship queue (Agent/MASTER_DATA.md): brands the catalogs
-- carry that nobody has curated yet, largest first. Curate one by adding a
-- row to seeds/brand_master.csv (or a redirect to seeds/brand_alias.csv) and
-- rebuilding the seeds. Reviewed monthly.

select
    BRAND_ID,
    BRAND_NAME,
    PRODUCT_COUNT,
    KROGER_PRODUCTS,
    WALMART_PRODUCTS,
    IS_AT_BOTH_RETAILERS,
    array_size(SPELLINGS) as SPELLING_COUNT,
    SPELLINGS,
    case
        when IS_AT_BOTH_RETAILERS then 'sold at both retailers: curate the canonical name'
        when array_size(SPELLINGS) > 1 then 'several spellings: confirm the canonical name'
        when PRODUCT_COUNT >= 20 then 'large brand: curate'
        else 'low priority'
    end as REVIEW_REASON

from {{ ref('dim_brand') }}
where CURATION_STATUS = 'auto'
order by IS_AT_BOTH_RETAILERS desc, PRODUCT_COUNT desc
