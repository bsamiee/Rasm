# [NO_UNKNOWN_REFERENCES]

`taraz/no-unknown-references` reports references to custom properties, custom media, and custom functions that neither the stylesheet nor its Stylelint `referenceFiles` define, and replaces core rules `no-unknown-custom-properties` and `no-unknown-custom-media`. Reference: [CSS Variables](https://drafts.csswg.org/css-variables-2/#using-variables).

## [01]-[REPORTS]

Each message names its case:
- `customProperty` -> `var()` or `@container style()` reads a custom property no declaration or `@function` parameter in scope defines
- `customMedia` -> media query names a `--` feature no `@custom-media` defines
- `function` -> dashed function call no `@function` defines
- `functionArity` -> custom function call with an argument count outside its required and declared parameters
- `functionArguments` -> custom function call whose arguments fail to parse

References inside `attr()` and `url()` stay unread.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]                 | [VALUE]                                                                 | [DEFAULT] |
| :-----: | :----------------------- | :---------------------------------------------------------------------- | :-------- |
|  [01]   | `ignoreCustomProperties` | Literal strings or `/pattern/flags` expressions matching property names | `[]`      |
|  [02]   | `ignoreCustomMedia`      | Literal strings or `/pattern/flags` expressions matching media names    | `[]`      |
|  [03]   | `ignoreFunctions`        | Literal strings or `/pattern/flags` expressions matching function names | `[]`      |

## [03]-[EXAMPLES]

Rejected:

```css
.a { color: var(--missing); }
@function --pick(--first, --second) { result: var(--first); }
.b { padding: --pick(1px); }
```

Accepted:

```css
:root { --ink: CanvasText; }
.a { color: var(--ink); }
@function --pick(--first, --second: 0) { result: var(--first); }
.b { padding: --pick(1px); }
```
