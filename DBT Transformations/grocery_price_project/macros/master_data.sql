{#
    Master data macros (Agent/MASTER_DATA.md, 2026-11-30). One implementation of
    each identity rule so every model derives the same key from the same text.
#}

{#- GS1 check digit for a GTIN body (the digits WITHOUT the check digit), any
    length up to 17. Weights are 3,1,3,1,... counted from the rightmost body
    digit, so the same expression serves UPC-A (11-digit body), EAN-13
    (12-digit body) and Kroger's 13-digit PRODUCT_ID. Leading zeros never
    change the result. Returns a one-character string; null for non-digit input. -#}
{% macro gtin_check_digit(body) -%}
    iff(
        regexp_like({{ body }}, '^[0-9]{1,17}$'),
        to_char(mod(10 - mod(
            {%- for p in range(1, 18) %}
            substr(lpad({{ body }}, 17, '0'), {{ p }}, 1)::int{{ ' * 3' if p is odd else '' }}{{ ' +' if not loop.last }}
            {%- endfor %}
        , 10), 10)),
        null
    )
{%- endmacro %}

{#- 14-digit GTIN from a body without check digit. -#}
{% macro gtin_14_from_body(body) -%}
    iff(regexp_like({{ body }}, '^[0-9]{1,13}$'), lpad({{ body }} || {{ gtin_check_digit(body) }}, 14, '0'), null)
{%- endmacro %}

{#- 14-digit GTIN from a complete code WITH its check digit (UPC-A 12, EAN-13
    13 or GTIN-14), null when the format or the check digit is wrong. -#}
{% macro gtin_14_from_code(code) -%}
    iff(
        regexp_like({{ code }}, '^[0-9]{12,14}$')
        and right({{ code }}, 1) = {{ gtin_check_digit('left(' ~ code ~ ', length(' ~ code ~ ') - 1)') }},
        lpad({{ code }}, 14, '0'),
        null
    )
{%- endmacro %}

{#- Brand key: the deterministic normaliser behind BRAND_ID. Repairs the common
    UTF-8 mojibake sequences the Walmart catalog carries ("NestlÃ©"), folds
    accented letters to ASCII, upper-cases and keeps only A-Z and 0-9, so
    "Land O' Lakes", "Land O Lakes" and "LAND O'LAKES" all become LANDOLAKES. -#}
{% macro brand_key(expr) -%}
    nullif(regexp_replace(translate(upper(
        replace(replace(replace(replace(replace(replace({{ expr }},
            'Ã©', 'é'), 'Ã¨', 'è'), 'Ã±', 'ñ'), 'Ã¡', 'á'), 'Ã³', 'ó'), 'Ã¼', 'ü')),
        'ÉÈÊËÁÀÂÄÃÍÌÎÏÓÒÔÖÕÚÙÛÜÑÇ',
        'EEEEAAAAAIIIIOOOOOUUUUNC'
    ), '[^A-Z0-9]', ''), '')
{%- endmacro %}
