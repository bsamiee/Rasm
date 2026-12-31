# [REQUIRE_TYPED_PROPERTY]

`taraz/require-typed-property` checks custom-property transitions and validates `@property` registrations in block and shorthand forms. Reference: [CSS Properties and Values](https://drafts.css-houdini.org/css-properties-values-api/#at-property-rule).

## [01]-[REPORTS]

Each message names its case:
- `untyped` -> transition of an unregistered or universal custom property without `allow-discrete`
- `invalidSyntax` -> quoted `syntax` naming a reserved keyword (including CSS-wide keywords). `syntax-string-no-invalid` checks the grammar itself
- `mismatchedInitialValue` -> concrete initial value outside the registered syntax
- `dependentInitialValue` -> typed initial value in a font or container unit, or a shorthand initial value that reads another custom property

Typed registrations hold a `syntax` other than `"*"` in the stylesheet or its Stylelint `referenceFiles`.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]               | [VALUE]                                                                                  | [DEFAULT] |
| :-----: | :--------------------- | :--------------------------------------------------------------------------------------- | :-------- |
|  [01]   | `registeredProperties` | Literal strings or `/pattern/flags` expressions matching properties registered by script | `[]`      |

## [03]-[EXAMPLES]

Rejected:

```css
.a { transition: --glow 200ms; }
@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100cqb; }
```

Accepted:

```css
@property --glow { syntax: "<number>"; inherits: false; initial-value: 0; }
@property --tier <integer>: 0;
.a { transition: --glow 200ms, --tier 200ms; }
```
