# Grocery Value Ontology

The single source of business definitions for the grocery value agent. Semantic
view descriptions and synonyms, agent instructions, and dbt mart docs all copy
from here. Change a definition here first, then propagate.

## Entities

| Entity | Meaning | Grain / key | Mart |
|---|---|---|---|
| Retailer | A grocery chain whose prices are collected: `kroger` or `walmart`. | `RETAILER` | attribute on every mart |
| Store | Where a price applies. Kroger: one of 81 Atlanta-area stores. Walmart: one virtual store, `Walmart (national online)`, because its catalog prices are national. | `STORE_ID` | `dim_store` |
| Product | One retailer's listing of an item. The same physical item at two retailers is two Products. | `RETAILER` + `PRODUCT_ID` (Kroger productId / Walmart itemId) | `dim_product` |
| Item (master product) | The physical item behind one or two Products, identified by its GS1 GTIN. Its golden record (name, brand, category, size) survives from the listings by fixed rules. | `MASTER_PRODUCT_ID` = `gtin:` + `GTIN_14`, else the Product's key | `dim_product_master` |
| Shared Product | An Item both retailers carry, proven by an identical GTIN. The only basis for like-for-like cross-retailer comparison. | `GTIN_14` (`UPC_A` is its 12-digit form) | `fct_cross_retailer_price_comparison` |
| Brand | A maker's or retailer's label, with one canonical name across both retailers. Store brands carry the owning retailer and a tier. | `BRAND_ID` (normalised brand text) | `dim_brand` |
| Price Observation | The price of a Product at a Store in a given week. | Product × Store × week | `fct_price_weekly` |
| Promotion | A temporary reduced price: Kroger `promo` price, or a Walmart sale price below its MSRP. | Price Observation where `IS_ON_PROMO` | `fct_price_weekly` |
| Unit Price | Effective price divided by normalized package size. | Product × Store, per `UNIT_BASIS` | summary/comparison marts |
| Recommendation | Whether now is a good time to buy, from the rule and the forecast. | Product (Kroger rolled up across stores; Walmart item) | `fct_buy_recommendation` |
| Basket | A shopper's list of items priced at each store. | Request-time (not stored) | `SP_COMPARE_BASKET` tool |

## Relationships

- A Retailer has many Stores; a Store belongs to one Retailer.
- A Retailer lists many Products; a Product belongs to one Retailer.
- An Item has one or two Products (one per Retailer); a Shared Product is an Item with both.
- A Shared Product links exactly one Kroger Product to one Walmart Product via `GTIN_14`.
- A Product has at most one Brand; a Brand has many Products at either or both Retailers.
- A Price Observation belongs to one Product and one Store.
- Every Product maps to zero or more Common Categories via the retailer category crosswalk.

Master and reference data (which entities are governed, their keys, sources,
stewardship and quality rules) are registered in `MASTER_DATA.md`.

## Definitions

**Regular price** — the non-sale shelf price (Kroger `regular`; Walmart MSRP when present).

**Effective price** — what a shopper pays that week: Kroger promo price if any, else
regular; Walmart sale price if any, else MSRP. Every "cheapest" answer uses this.

**Exact match vs comparable** — *exact match*: same UPC at both retailers, a true
like-for-like comparison. *Comparable*: same Common Category, possibly a different
brand or size; label it as such and compare unit prices, never sticker prices.

**Kroger price for a comparison** — by default the **lowest** effective price across
Kroger stores (with the store named) and the **median** across stores; a specific
store, ZIP, or city when the shopper asks.

**Common Category** — a retailer-neutral category (e.g. Dairy, Snacks) from the
hand-curated crosswalk seed `retailer_category_crosswalk.csv`. The categories
themselves, and whether each is food or shelf-stable by default, are reference data
in `common_category.csv`.

**Unit price / unit basis** — effective price per ounce (weight), fluid ounce (volume),
or item (count), from the parsed package size; pounds, grams, liters and gallons are
converted. Multipacks are multiplied out. Compare only within the same unit basis. Each
parse carries `PARSE_CONFIDENCE` (`high`, `low`, `none`); state it when it's not `high`.

**Food vs grocery** — *grocery*: anything the retailer sells that maps to a common
category, including household departments (cleaning, beauty, pet care). *Food*: food or
drink categories only. Food questions, per-ounce rankings and price trends use food.

**Brand** — one canonical name per brand (`dim_brand`), so "Land O' Lakes", "Land O
Lakes" and "LAND O'LAKES" are one brand. Brand questions group by the canonical
`BRAND`, never by the retailer's raw spelling (`BRAND_RAW`).

**Store brand** — a retailer's own label (e.g. Kroger, Simple Truth, Private Selection;
Great Value, Marketside, Walmart Private Label), marked in the brand master
(`brand_master.csv`, `OWNER_RETAILER` and `STORE_BRAND_TIER`). Walmart's "Generic"
label counts as its private label; "Unbranded" is missing data, not a brand.
Store-brand savings = its unit price vs the national-brand median in the same
Common Category and unit basis.

**Price drop / mover** — change in effective price between the current week and N
weeks ago (4, 8, or 12), in dollars and percent, for the same Product at the same Store.

**Historic low** — the lowest effective price observed for that Product at that Store
in the collected history. "History" means only what this pipeline has collected
(Kroger since August 2026, Walmart since September 2026).

**Deal quality** — `GENUINE`: promo price at or below the item's own historic regular-price
median by a meaningful margin. `ORDINARY`: a routine promo the item gets often.
`INFLATED_REFERENCE`: the "was" price (e.g. Walmart MSRP) sits above anything this
item has actually sold for, so the advertised discount overstates the saving.

**Typical price (for timing)** — one weekly price per product: Kroger's median across
the stores observed that week, Walmart's national price. Rule and forecast both use it.

**Rule signal** — current typical price vs the item's own trailing history:
`GOOD_PRICE` (at its historic low, or at/below its 25th percentile *and* below its median),
`HIGH_PRICE` (at/above its 75th percentile *and* above its median), `TYPICAL` (between),
`STABLE_PRICE` (the price never changed — there's no better time to wait for),
`INSUFFICIENT_HISTORY` (fewer than 6 weekly observations). The median conditions stop an
item's usual price from reading as "good" just because it rarely goes on sale.

**Forecast** — a Snowflake ML projection of the next 6 weeks of typical price, with an
80% interval, trained weekly on the forecast scope (today: products carried by both
retailers) for items with 8+ observed weeks and at least one price change. A second
opinion only; it never overrides the rule signal. A forecast may point to a price the
item has actually sold at, never below its observed low; when the raw forecast went
lower than that, the answer says the forecast is tentative.

**Recommendation** — `BUY_NOW` (good price, forecast doesn't expect lower),
`BUY_NOW_OR_WAIT` (good price, but the forecast expects lower by `RETURN_BY_WEEK`),
`WAIT` (high price; `RETURN_BY_WEEK` when the forecast expects lower), `NEUTRAL`
(typical or stable price — buy when needed), `INSUFFICIENT_HISTORY`.

**Shelf-stable / stock-up candidate** — shelf-stable: Kroger temperature `ambient`, or a
Walmart item in a shelf-stable Common Category. Stock-up candidate: shelf-stable and
currently `GOOD_PRICE` or at its historic low.

**Cheaper-than % (percentile rank)** — the share (0-100) of the other weeks in the trailing
12-week window whose typical price was higher than this week's: "cheaper than 82% of the
last 12 weeks". A price that never changes scores 0. Defined from 6 observed weeks
(`fct_buy_recommendation.CHEAPER_THAN_PCT`). The basket watch uses the same formula on a
tracked basket's weekly total.

**Basket watch** — a saved basket tracked weekly (`07_basket_watch.sql`). Weekly total =
the sum of each tracked product's typical price, carrying an item's last price over a week
it was not collected; only weeks where every item has a price count. Good time to buy =
cheaper-than % at or above the basket's threshold (default 75) with 6+ weeks of history;
the same test applies to each item.

**Look-alike (better buy)** — for an item in a tracked basket: another product at the same
retailer with the same product type and unit basis, its size parsed with high confidence,
10-70% cheaper per unit (bigger gaps are size-parse errors), currently listed, and itself
at a good cheaper-than %. Up to 3 per item, cheapest per unit first.

**Category price index** — weekly chained Jevons index per Retailer × Common Category:
the geometric mean of week-over-week price ratios across products observed in both
weeks (the method behind CPI elementary aggregates). Base week = 100.

**Data as of** — the most recent collection date behind an answer. Prices are collected
weekly; stock levels are as of that collection, not live.

## Scope

In scope: Kroger (81 Atlanta-area stores) and Walmart (national online catalog, Food
department) prices, promotions, unit prices, store brands, availability as of the
last collection, history-based timing, baskets, and category trends.

Out of scope: nutrition or medical advice, other retailers, coupons, loyalty or
membership pricing, delivery fees, forecasts beyond 6 weeks, live in-store stock
guarantees.

## Additions 2026-11-15

**Product Type** — what an item *is*, as a short lowercase noun phrase
("peanut butter", "whole turkey", "turkey lunch meat", "cat food"), independent
of brand, flavor and size. Produced per food product by a Cortex model
(`GROCERY_ML.PRODUCT_TYPE`; 3,488 types) and carried on Product as
`PRODUCT_TYPE`. Like-for-like comparisons that are not exact-UPC matches —
per-ounce rankings, store-brand savings, substitutes, "similar items" — are
made *within* a product type. Non-food products have no type.

**Shopper** — the person the agent serves (today one: `CURRENT_USER()`). The
agent remembers, per shopper: Preferences (home ZIP, preferred Kroger stores,
free-text notes), named Shopping Lists (items as typed, optionally resolved to
a Product), Price Watches (a Product and an optional target price; checked
weekly, raising Price Alerts when the lowest current price is at or below the
target or at a historic low), and Feedback on answers (1–5). This state lives
in hybrid tables in `GROCERY_APP` and is read and written only through the
agent's tools; the price marts remain read-only for the agent.

## Additions 2026-11-27 — healthy week basket

**Food group / TFP category** — the USDA Thrifty Food Plan (2021) market-basket
group and subcategory of a Kroger food product (vegetables: dark-green, red and
orange, legumes, starchy, other; fruits: whole, 100% juice; grains: whole-grain
staple, whole-grain cereal, refined staple, other; dairy: low-fat, higher-fat,
cheese; protein: meats, poultry, eggs, seafood, nuts/seeds/soy; "other" for the
plan's miscellaneous categories, snacks and unmapped items). Assigned by the
first matching regex rule of the `diet_category_map` seed over `PRODUCT_TYPE`.
Lives on `dim_product_diet`.

**Whole food** — a plain product that is judged healthy without nutrition facts:
raw or plain frozen produce (the FDA "healthy" rule qualifies them outright),
shell eggs, plain raw cuts of meat, poultry and fish, plain dry grains, plain
nuts and tofu. Anything canned, dried, seasoned, breaded, smoked, cured or
sauced is judged by its facts.

**Healthy status** — `whole_food` | `meets_limits` | `fails` | `no_facts`. The
limits are the FDA "healthy" claim's per-serving caps (sodium 230 mg for every
group; added sugar 1 g, 2.5 g dairy, 5 g grains; saturated fat 1 g, 2 g dairy,
eggs, meat and poultry), held in the `diet_guideline` seed. Kroger's feed omits
zero-valued nutrients, so a missing line on a label that has facts is read as 0.
The claim's whole-grain / food-group-equivalent test is not applied.

**Diet status (with provenance)** — per product: `VEGAN_STATUS` (declared |
whole_food_plant | no_animal_ingredients_found | excluded | unknown),
`VEGETARIAN_STATUS`, `KOSHER_HALAL_STATUS` (declared_kosher |
inherently_kosher_whole_food | excluded | unknown). Evidence = manufacturer
declarations, allergen "Contains" flags and word-boundary regexes over the
ingredient statement. A meat, poultry or fish product is excluded for vegan and
vegetarian whatever its declaration says. Kosher and halal are one option
(owner decision): kosher-declared items plus plain whole foods; pork,
shellfish, alcohol, fish without scales and any meat or poultry not declared
kosher are excluded; halal shoppers are told to confirm meat and poultry.
Nothing is labelled "halal-certified" (61 declarations in the catalog).

**Healthy week basket** — `SP_SUGGEST_WEEKLY_BASKET(BUDGET, DIET, ZIP, PROFILE,
MAX_ITEMS)`: the budget is split by TFP cost share per subcategory (profile
`adult` = mean of the male and female 20-50 tables; the miscellaneous ~8% is
left unallocated and reported); a subcategory with no eligible item passes its
dollars to the diet's alternatives; the best **value** item wins a category
(0.5 x Cheaper-than % + 0.3 x price per pound within the category + 0.2 x
Kroger nutritional rating); pass 1 one item per category, pass 2 a second item
where under target, pass 3 quantities until the budget or targets are met. The
narrative is written by Claude Haiku from the numbered picks only, and every
line must carry a valid `[n]` tag. Saved as a Basket watch, so the Sunday check
and alerts apply. General USDA/FDA guidance, not nutrition advice.
