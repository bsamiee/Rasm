# [NO_UNKNOWN_REFERENCES]

`taraz/no-unknown-references` resolves dashed names against the stylesheet and Stylelint's `referenceFiles`. It covers function parameters and locals, custom property names in style queries, and custom media in `@import`, `@custom-media`, and `if(media())` in addition to ordinary `var()` and `@media` reads.

Stylelint's native unknown custom property and media rules also read reference files. Taraz takes ownership to compare decoded identifiers and resolve parameters and locals through function calls. [CSS Variables](https://drafts.csswg.org/css-variables-2/#using-variables) · [CSS Custom Functions](https://drafts.csswg.org/css-mixins-1/#function-rule)

## [01]-[REPORTS]

Each message names its case:
- `customProperty` -> `var()` or `@container style()` reads a custom property no declaration or `@function` parameter in scope defines
- `customMedia` -> media query names a `--` feature no `@custom-media` defines
- `customMediaCycle` -> the effective `@custom-media` definitions in the sheet and its reference files depend on one another in a cycle
- `function` -> dashed function call no `@function` defines
- `functionArity` -> a call that ends before the last parameter without a default or supplies more arguments than declared
- `functionArguments` -> custom function call whose arguments fail to parse
- `functionArgumentType` -> a concrete argument outside its parameter type when the result depends on it and no fallback supplies the value
- `functionDefaultType`, `functionReturnType` -> a concrete default or result outside its declared CSS type
- `functionSignature` -> concrete arguments that invalidate the result of every applicable definition of the function

Attribute names in `attr()` are independent of custom properties. The rule checks substitutions in the arguments and skips `url()` contents. Values requiring runtime substitution have no static type verdict.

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
@function --pick(--first, --second) { result: var(--second); }
.b { padding: --pick(1px); }
@function --gap(--size <length>: red) returns <length> { result: var(--size); }
.c { padding: --gap(2rem 4rem); }
```

Accepted:

```css
:root { --ink: CanvasText; }
.a { color: var(--ink); }
@function --pick(--first, --second: 0) { result: var(--first); }
.b { padding: --pick(1px); }
@function --gap(--size <length>: 1rem) returns <length> { result: var(--size); }
.c { padding: --gap(2rem); }
```
