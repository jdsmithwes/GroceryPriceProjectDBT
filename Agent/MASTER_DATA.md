# Master data register

The governed entities of the grocery price project: what counts as master or
reference data, its key, where it comes from, who owns it and which object
every consumer must read. `ONTOLOGY.md` defines the business meaning; this
file governs the data behind it. Phase 1 established 2026-11-30.

Principles:

- **One key, one home.** Each entity has one golden key and one governed dbt
  object. Marts, the semantic view, agents, Streamlit and ops sensors read
  that object; nothing re-derives an identity or keeps a private list.
- **Standards where they exist.** Product identity is the GS1 GTIN. Practice
  follows DAMA-DMBOK master/reference data management: a register, named
  stewardship, survivorship rules, quality rules, change control.
- **dbt-native.** Master and reference data are seeds and models in
  `DBT Transformations/grocery_price_project`, tested by dbt, versioned in
  git, applied sandbox → PR → prod like every other change. No MDM product.
- **Keys never change meaning.** `PRODUCT_KEY` (`retailer:product_id`) and
  `STORE_ID` are unchanged; the new identities sit beside them.

## Domain register

| Domain | Type | Golden key | System of record | Steward | Governed object | Consumers |
|---|---|---|---|---|---|---|
| Retailer | Reference | `RETAILER_CODE` | seed `retailer` | owner | `GROCERY_RAW.DBT_RETAILER` | every `RETAILER` column (tested by `relationships`) |
| Store | Master | `STORE_ID` | Kroger Locations API; virtual `walmart_national` | owner | `dim_store` | price marts, semantic view `STORES`, basket tools |
| Product (listing) | Master | `PRODUCT_KEY` | Kroger Products API, Walmart catalog | owner | `dim_product` | every price mart, search index, apps |
| Product (item) | Master | `MASTER_PRODUCT_ID` = `gtin:` + `GTIN_14`, else `PRODUCT_KEY` | derived in `int_retailer_product_identity`; upcdatabase.org enrichment | owner | `dim_product_master` | cross-retailer comparison, item counts |
| Brand | Master | `BRAND_ID` | seeds `brand_master` + `brand_alias`; auto rows from the catalogs | owner | `dim_brand` | `dim_product.BRAND`, semantic view `BRANDS`, store-brand flags |
| Common category | Reference | `COMMON_CATEGORY` | seed `common_category` | owner | `GROCERY_RAW.DBT_COMMON_CATEGORY` | `IS_FOOD`, `IS_SHELF_STABLE`, category index |
| Category crosswalk | Reference | (`RETAILER`, `SOURCE_CATEGORY`, `SOURCE_SUBCATEGORY`) | seed `retailer_category_crosswalk` | owner | `int_retailer_product_categories` | `dim_product` categories |
| Unit basis | Reference | `UNIT_BASIS` | seed `unit_basis` | owner | `GROCERY_RAW.DBT_UNIT_BASIS` | unit prices, `dim_product.UNIT_BASIS` |
| Diet rules | Reference | guideline rows, `TFP_CATEGORY` | seeds `diet_guideline`, `diet_category_map` (USDA, DGA, FDA sources in the rows) | owner | `dim_product_diet` | healthy week basket |
| Geography | Reference | `ZIP_CODE` | US Census Gazetteer 2025 | owner | seed `zip_centroids_ga` | nearest-store answers |

Not master data (transactional or derived): weekly price observations,
availability, forecasts, buy recommendations, baskets, ops events, agent
memory.

Steward: the project owner, for every domain. The column exists so the role
survives a hand-off.

## Identity rules

### Product: GTIN

`int_retailer_product_identity` derives one `GTIN_14` per listing with the
macros in `macros/master_data.sql`:

| Retailer | Source | Rule |
|---|---|---|
| Kroger | `PRODUCT_ID` (13 digits) | The GTIN body without its check digit. `gtin_14_from_body` computes the GS1 check digit and appends it. `GTIN_SOURCE = kroger_product_id`. |
| Walmart | `UPC` (12-digit UPC-A) | `gtin_14_from_code` verifies the check digit and left-pads to 14. Delisted items carry the code behind a `deleted_` prefix and are still identified (`walmart_upc_delisted`). Null when the code is missing or fails verification. |

`MASTER_PRODUCT_ID` is `gtin:` + `GTIN_14`, or the listing's `PRODUCT_KEY`
when it has no GTIN, so it is never null. A shared product is two listings
with the same `GTIN_14`; `int_retailer_common_upcs` and
`fct_cross_retailer_price_comparison` are keyed by it (`UPC_A` is kept as the
12-digit form).

### Brand: key, alias, master

1. `brand_key(text)`: repair common UTF-8 mojibake (`NestlÃ©` → `Nestlé`),
   upper-case, fold accented letters to ASCII, keep only `A–Z0–9`. Deterministic:
   `Land O' Lakes`, `Land O Lakes`, `LAND O'LAKES` → `LANDOLAKES`.
2. `brand_alias`: redirects a key (`GENERIC` → `WALMARTPRIVATELABEL`,
   `THEALLENS` → `ALLENS`) or suppresses it (`UNBRANDED` → no brand).
3. `brand_master`: curated `BRAND_ID` → canonical `BRAND_NAME`, with
   `OWNER_RETAILER` and `STORE_BRAND_TIER` for private labels.
4. `dim_brand`: every curated row plus every uncurated key found in the
   catalogs (`CURATION_STATUS = 'auto'`, name = most common spelling,
   preferring mixed case). `dim_product.BRAND_ID` always exists here.

Owner decisions (2026-11-30): Walmart's `Generic` label is a store brand
named **Walmart Private Label** (tier core). Walmart's `Unbranded` is missing
data, not a brand. The former `private_label_brands` seed is merged into
`brand_master`.

### Product master survivorship (`dim_product_master`)

| Attribute | Precedence |
|---|---|
| `MASTER_PRODUCT_NAME` | upcdatabase.org title → Kroger description → Walmart name (`NAME_SOURCE`) |
| `BRAND_ID` | Kroger listing → Walmart listing; `BRAND_CONFLICT` when both exist and differ |
| `PRIMARY_COMMON_CATEGORY` | Kroger → Walmart; `CATEGORY_CONFLICT` when both exist and differ |
| `PACKAGE_QUANTITY`, `UNIT_BASIS` | the listing with `PARSE_CONFIDENCE = 'high'`, Kroger first; else Kroger, else Walmart (`SIZE_SOURCE_PRODUCT_KEY`) |

### Brand hierarchy (phase 2)

`brand_master.PARENT_BRAND_ID` links a sub-brand to its parent (Diet Coke →
Coca-Cola, Light & Fit → Dannon, Simple Truth Organic → Simple Truth); two
levels at most. `dim_brand` exposes `PARENT_BRAND_ID`, `PARENT_BRAND_NAME`,
`BRAND_FAMILY_ID` and `BRAND_FAMILY_NAME` (the top of the chain, the brand
itself when it has no parent), and `dim_product` carries `BRAND_FAMILY`. The
golden record's `BRAND_CONFLICT` is a disagreement between **families**;
`IS_SUB_BRAND_DIFFERENCE` marks same family, different sub-brand, which is
information, not a conflict. Compare a brand across retailers by family when
one retailer lists the parent and the other the sub-brand.

## Quality rules

All are dbt tests and run with every sandbox build and in CI.

| Domain | Rule |
|---|---|
| Product | `PRODUCT_KEY` unique, not null. `MASTER_PRODUCT_ID` not null and present in `dim_product_master`. `GTIN_14` is 14 digits (check digit verified at derivation). `BRAND_ID` exists in `dim_brand`. `RETAILER` exists in `retailer`. `UNIT_BASIS` exists in `unit_basis`. |
| Product master | `MASTER_PRODUCT_ID` unique; `GTIN_14` unique; `RETAILER_COUNT` in (1, 2); name not null. |
| Brand | `BRAND_ID` unique; `BRAND_NAME` unique in the seed; every alias target exists in `brand_master`; `CURATION_STATUS` in (curated, auto). |
| Store | `STORE_ID` unique; Kroger rows have a 5-digit ZIP and coordinates inside Georgia's bounding box. |
| Category | every crosswalk `COMMON_CATEGORY` exists in `common_category`; `CROSSWALK_STATUS` never `unmapped` (warn). |
| Reference seeds | primary key unique and not null; enumerations (`PRICE_SCOPE`, `MEASURE_TYPE`) closed. |

## History

`GROCERY_MARTS.MASTER_DATA_HISTORY` keeps a type-2 history of the three
golden records (product, brand, store): one open row per record and a closed
row for every earlier version, with the governed attributes as a VARIANT.
`SP_SNAPSHOT_MASTER_DATA()` (`Snowflake Scripts/Master Data/01_master_data_history.sql`)
runs weekly from the Sunday task after the product refresh and after any seed
change by hand; a run with no changes writes nothing. `V_MASTER_DATA_CHANGES`
lists each change with the keys that differed. Volatile values (listing
counts, collection timestamps) are not part of the record.

## Stewardship

Three views in `GROCERY_MARTS` are the review queue. Since phase 2 the ops
layer watches them: checks `md_brands_uncurated` (warn at 5 uncurated brands
with 10+ listings), `md_categories_unmapped` (warn at 1) and
`md_product_conflicts` (warn at 200) run with the daily quality sensors
(`Snowflake Scripts/Ops/09_master_data_sensors.sql`), with runbook entries
`md_brands`, `md_categories`, `md_conflicts` naming the seed to edit. The
quality and improvement agents may file a `seed_row` proposal carrying the
exact CSV line; approving it records the decision, the row still goes in
through a PR.

| View | Shows | Fix |
|---|---|---|
| `md_review_brands` | uncurated brands, cross-retailer and largest first | add to `seeds/brand_master.csv`, or redirect a spelling in `seeds/brand_alias.csv` |
| `md_review_categories` | retailer category labels missing from the crosswalk | add the label to `seeds/retailer_category_crosswalk.csv` (blank `COMMON_CATEGORY` to exclude) |
| `md_review_product_conflicts` | shared products whose two listings disagree on brand or category | usually a missing alias or a crosswalk refinement |

Change control: a master or reference data change is a seed edit in a PR from
`dev` to `main`, built in the sandbox first (`dbtg build --target sandbox
--select <seed>+`). The PR says which domain changed and why. Git history is
the audit log. After merge: `dbtg seed --select <seed>` then the dependent
dynamic tables refresh on their own cycle.

First curation pass (2026-11-30): every auto brand with 7 or more listings
was reviewed and promoted (558 curated brands), placeholder labels (Fresh
Produce, Fresh Berries, Bakery, ONLINE) were suppressed, and the six unmapped
category labels were mapped or excluded. Left in the queue on purpose:

- **Parent brand vs sub-brand** conflicts (Coca-Cola vs Diet Coke, Dannon vs
  Light & Fit, Hormel vs Natural Choice, Nabisco vs Honey Maid): Kroger lists
  the parent, Walmart the sub-brand. Both are real brands; resolving them needs
  a parent-brand column, not an alias.
- **Category conflicts on shared products** (about 125): Walmart's broad
  "Pantry" subcategories mix items that Kroger splits (Pantry staples holds
  pasta sauce and steak sauce). A crosswalk edit would fix some and break
  others; the fix is a product-type-based category.

## Phase 2 (built 2026-11-30)

Brand hierarchy, master data history and the stewardship sensors above.
Match candidates for the 538 Walmart listings without a GTIN were dropped:
only 8 of them carry both a brand and a parsed package size, so there is
nothing reliable to match on; they stay single-retailer items.

## Phase 3 candidates

Product-type-based common category for Walmart; fuzzy matching of products without a GTIN (name, brand, size);
slowly-changing history for products and stores; ops sensors on the review
queues and agent-proposed aliases via `OPS_PROPOSAL`; `contract: enforced` on
the master models; Walmart store-level identity if store pricing is ever
collected.
