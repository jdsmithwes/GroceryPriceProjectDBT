{{ config(materialized='view') }}

-- Master data stewardship queue (Agent/MASTER_DATA.md): retailer category
-- labels that the crosswalk does not know yet, with the products they carry.
-- Fix by adding the label to seeds/retailer_category_crosswalk.csv (blank
-- COMMON_CATEGORY to exclude it on purpose) and rebuilding the seed.

select
    RETAILER,
    SOURCE_CATEGORY,
    SOURCE_SUBCATEGORY,
    count(distinct PRODUCT_ID) as PRODUCTS,
    min(PRODUCT_ID) as EXAMPLE_PRODUCT_ID

from {{ ref('int_retailer_product_categories') }}
where CROSSWALK_STATUS = 'unmapped'
group by RETAILER, SOURCE_CATEGORY, SOURCE_SUBCATEGORY
order by PRODUCTS desc
