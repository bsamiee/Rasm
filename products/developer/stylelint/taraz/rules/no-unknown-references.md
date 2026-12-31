# [NO_UNKNOWN_REFERENCES]

`taraz/no-unknown-references` reports undefined dashed names and invalid custom function calls against the stylesheet and Stylelint's `referenceFiles`. It covers function parameters and locals, custom properties in `var()` and style queries, and custom media in `@media`, `@import`, `@custom-media`, and `if(media())`.

Unlike Stylelint's native rules for unknown custom properties and media, this rule compares decoded identifiers and resolves parameters and locals through function calls. References: [CSS Variables](https://drafts.csswg.org/css-variables-2/#using-variables), [CSS Custom Functions](https://drafts.csswg.org/css-mixins-1/#function-rule).

## [01]-[REPORTS]

Each message names its case:
- `customProperty` -> `var()` or `@container style()` reading a custom property undefined by declarations and `@function` parameters in scope
- `customMedia` -> media query naming a `--` feature no `@custom-media` defines
- `customMediaCycle` -> effective `@custom-media` definitions in the sheet and its reference files forming a cycle
- `function` -> dashed function call no `@function` defines
- `functionArity` -> call ending before the last parameter without a default or supplying more arguments than declared
- `functionArguments` -> custom function call whose arguments fail to parse
- `functionArgumentType` -> concrete argument outside its parameter type when the result depends on it and no fallback supplies the value
- `functionDefaultType`, `functionReturnType` -> concrete default or result outside its declared CSS type
- `functionSignature` -> concrete arguments invalidating the result of every applicable definition of the function

Attribute names in `attr()` are independent of custom properties. Checks inspect substitutions in arguments and skip `url()` contents. Values requiring runtime substitution have no static type verdict.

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
