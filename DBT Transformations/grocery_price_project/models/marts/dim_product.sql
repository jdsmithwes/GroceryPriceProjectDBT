{{ config(
    materialized='dynamic_table',
    target_lag='downstream',
    snowflake_warehouse='COMPUTE_WH',
    refresh_mode='FULL'
) }}

-- One row per retailer listing (ontology: Product). The same physical item
-- at both retailers is two rows that share a MASTER_PRODUCT_ID / GTIN_14
-- (int_retailer_product_identity) and are linked by UPC_A / MATCHED_PRODUCT_ID
-- when int_retailer_common_upcs proves they're identical. dim_product_master
-- is the one-row-per-item golden record above this table.
--
-- IS_GROCERY = the item maps to a common category in the crosswalk. That
-- filters out Walmart's Flower Shop / Food Gifts, but still includes
-- household departments (Beauty, Pet Care, Cleaning, Sporting Goods...).
-- IS_FOOD = at least one of its categories is food or drink (common_category
-- seed, IS_FOOD) — use it for food questions, per-ounce rankings and category
-- trends, or lipstick ($999/oz) and cat food show up.
--
-- BRAND is the canonical name from dim_brand (brand master); BRAND_RAW is the
-- retailer's own spelling. IS_STORE_BRAND / STORE_BRAND_TIER come from the
-- brand master's owner retailer and tier.
--
-- PACKAGE_QUANTITY / UNIT_BASIS / PARSE_CONFIDENCE come from
-- int_product_unit_size (per-ounce pricing).
--
-- IS_SHELF_STABLE: Kroger has a real signal (TEMPERATURE = 'Ambient').
-- Walmart has none, so it falls back to the primary common category's
-- IS_SHELF_STABLE_DEFAULT (common_category seed).

with category_ref as (

    select
        COMMON_CATEGORY,
        IS_FOOD,
        IS_SHELF_STABLE_DEFAULT

    from {{ ref('common_category') }}

),

categories as (

    select
        c.RETAILER,
        c.PRODUCT_ID,
        array_agg(distinct c.COMMON_CATEGORY) within group (order by c.COMMON_CATEGORY) as COMMON_CATEGORIES,
        min(c.COMMON_CATEGORY) as PRIMARY_COMMON_CATEGORY,
        max(c.SOURCE_CATEGORY) as SOURCE_CATEGORY,
        max(c.SOURCE_SUBCATEGORY) as SOURCE_SUBCATEGORY,
        boolor_agg(coalesce(r.IS_FOOD, false)) as IS_FOOD

    from {{ ref('int_retailer_product_categories') }} c
    left join category_ref r
        on r.COMMON_CATEGORY = c.COMMON_CATEGORY
    where c.CROSSWALK_STATUS = 'mapped'
    group by c.RETAILER, c.PRODUCT_ID

),

matches as (

    select UPC_A, KROGER_PRODUCT_ID, WALMART_ITEM_ID
    from {{ ref('int_retailer_common_upcs') }}

),

kroger as (

    select
        'kroger' as RETAILER,
        k.PRODUCT_ID,
        k.DESCRIPTION as PRODUCT_NAME,
        k.BRAND as BRAND_RAW,
        k.SIZE as SIZE_TEXT,
        k.UPC,
        m.UPC_A,
        m.WALMART_ITEM_ID as MATCHED_PRODUCT_ID,
        c.PRIMARY_COMMON_CATEGORY,
        c.COMMON_CATEGORIES,
        coalesce(c.SOURCE_CATEGORY, k.CATEGORIES) as SOURCE_CATEGORY,
        c.SOURCE_SUBCATEGORY,
        coalesce(c.IS_FOOD, false) as IS_FOOD,
        k.TEMPERATURE,
        c.PRODUCT_ID is not null and k.TEMPERATURE = 'Ambient' as IS_SHELF_STABLE,
        null::number(3, 2) as CUSTOMER_RATING,
        null::number as NUM_REVIEWS,
        k.IMAGE_URL,
        k.COLLECTED_AT as DATA_AS_OF

    from {{ ref('int_kroger_product_catalog_current') }} k
    left join categories c
        on c.RETAILER = 'kroger'
        and c.PRODUCT_ID = k.PRODUCT_ID
    left join matches m
        on m.KROGER_PRODUCT_ID = k.PRODUCT_ID

),

walmart_latest as (

    select *
    from {{ ref('stg_walmart_product_catalog') }}
    qualify row_number() over (
        partition by ITEM_ID
        order by COLLECTED_AT desc, INGESTED_FILENAME desc
    ) = 1

),

walmart as (

    select
        'walmart' as RETAILER,
        w.ITEM_ID as PRODUCT_ID,
        w.NAME as PRODUCT_NAME,
        w.BRAND_NAME as BRAND_RAW,
        null::varchar as SIZE_TEXT,
        w.UPC,
        m.UPC_A,
        m.KROGER_PRODUCT_ID as MATCHED_PRODUCT_ID,
        c.PRIMARY_COMMON_CATEGORY,
        c.COMMON_CATEGORIES,
        c.SOURCE_CATEGORY,
        c.SOURCE_SUBCATEGORY,
        coalesce(c.IS_FOOD, false) as IS_FOOD,
        null::varchar as TEMPERATURE,
        coalesce(r.IS_SHELF_STABLE_DEFAULT, false) as IS_SHELF_STABLE,
        try_to_number(w.CUSTOMER_RATING, 3, 2) as CUSTOMER_RATING,
        try_to_number(w.NUM_REVIEWS) as NUM_REVIEWS,
        w.MEDIUM_IMAGE as IMAGE_URL,
        w.COLLECTED_AT as DATA_AS_OF

    from walmart_latest w
    left join categories c
        on c.RETAILER = 'walmart'
        and c.PRODUCT_ID = w.ITEM_ID
    left join category_ref r
        on r.COMMON_CATEGORY = c.PRIMARY_COMMON_CATEGORY
    left join matches m
        on m.WALMART_ITEM_ID = w.ITEM_ID

),

unioned as (

    select * from kroger
    union all
    select * from walmart

)

select
    u.RETAILER,
    u.PRODUCT_ID,
    u.PRODUCT_NAME,

    ---------- brand (dim_brand: brand master + brand_alias + hierarchy)
    b.BRAND_NAME as BRAND,
    u.BRAND_RAW,
    i.BRAND_ID,
    b.BRAND_FAMILY_ID,
    b.BRAND_FAMILY_NAME as BRAND_FAMILY,

    u.SIZE_TEXT,
    u.UPC,
    u.UPC_A,
    u.MATCHED_PRODUCT_ID,

    ---------- master identity (int_retailer_product_identity)
    i.GTIN_14,
    i.GTIN_SOURCE,
    i.MASTER_PRODUCT_ID,

    u.PRIMARY_COMMON_CATEGORY,
    u.COMMON_CATEGORIES,
    u.SOURCE_CATEGORY,
    u.SOURCE_SUBCATEGORY,
    u.TEMPERATURE,
    u.IS_SHELF_STABLE,
    u.CUSTOMER_RATING,
    u.NUM_REVIEWS,
    u.IMAGE_URL,
    u.DATA_AS_OF,
    u.PRIMARY_COMMON_CATEGORY is not null as IS_GROCERY,
    u.IS_FOOD,
    u.UPC_A is not null as HAS_EXACT_MATCH,
    u.RETAILER || ':' || u.PRODUCT_ID as PRODUCT_KEY,

    ---------- package size (int_product_unit_size)
    s.PACKAGE_QUANTITY,
    s.UNIT_BASIS,
    s.ITEMS_IN_PACKAGE,
    coalesce(s.PARSE_CONFIDENCE, 'none') as PARSE_CONFIDENCE,

    ---------- store brand (brand master owner retailer + tier)
    coalesce(b.IS_STORE_BRAND, false) as IS_STORE_BRAND,
    b.STORE_BRAND_TIER,

    ---------- product type (GROCERY_ML.PRODUCT_TYPE, Cortex-labeled; food only)
    pt.PRODUCT_TYPE

from unioned u
left join {{ ref('int_retailer_product_identity') }} i
    on i.RETAILER = u.RETAILER
    and i.PRODUCT_ID = u.PRODUCT_ID
left join {{ ref('dim_brand') }} b
    on b.BRAND_ID = i.BRAND_ID
left join {{ ref('int_product_unit_size') }} s
    on s.RETAILER = u.RETAILER
    and s.PRODUCT_ID = u.PRODUCT_ID
left join {{ source('ml', 'product_type') }} pt
    on pt.PRODUCT_KEY = u.RETAILER || ':' || u.PRODUCT_ID
