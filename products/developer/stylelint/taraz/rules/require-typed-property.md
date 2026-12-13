# [REQUIRE_TYPED_PROPERTY]

`taraz/require-typed-property` reports custom properties that need a typed `@property` registration to work, and registrations with invalid initial values. Reference: [@property](https://developer.mozilla.org/en-US/docs/Web/CSS/@property).

## [01]-[REPORTS]

Each message names its case:
- `untyped` -> custom property in a `style()` range query, a transition without `allow-discrete`, or `@keyframes` stops of differing values
- `dependentInitialValue` -> typed `@property` `initial-value` in a font, viewport, or container unit, or a percentage its `syntax` excludes

Typed registrations hold a `syntax` other than `"*"` in the stylesheet or its Stylelint `referenceFiles`.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]               | [VALUE]                                                                                  | [DEFAULT] |
| :-----: | :--------------------- | :--------------------------------------------------------------------------------------- | :-------- |
|  [01]   | `registeredProperties` | Literal strings or `/pattern/flags` expressions matching properties registered by script | `[]`      |

## [03]-[EXAMPLES]

Rejected:

```css
.a { opacity: if(style(--tier > 0): 1; else: 0); transition: --glow 200ms; }
@property --hero-h { syntax: "<length>"; inherits: false; initial-value: 100dvb; }
```

Accepted:

```css
@property --tier { syntax: "<integer>"; inherits: false; initial-value: 0; }
@property --glow { syntax: "<number>"; inherits: false; initial-value: 0; }
.a { opacity: if(style(--tier > 0): 1; else: 0); transition: --glow 200ms; }
```
