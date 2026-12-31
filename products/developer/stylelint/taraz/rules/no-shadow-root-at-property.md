# [NO_SHADOW_ROOT_AT_PROPERTY]

`taraz/no-shadow-root-at-property` reports `@property` in a shadow root stylesheet; browsers ignore it there. Reference: [@property](https://developer.mozilla.org/en-US/docs/Web/CSS/@property).

## [01]-[REPORTS]

Stylesheets target a shadow root when selecting `:host`, `:host-context()`, or `::slotted()`. Stylesheets selecting `:root` alongside those selectors serve the document and stay unreported.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]            | [VALUE]                                                              | [DEFAULT] |
| :-----: | :------------------ | :------------------------------------------------------------------- | :-------- |
|  [01]   | `allowSharedSheets` | Literal strings or `/pattern/flags` expressions matching sheet paths | `[]`      |

## [03]-[EXAMPLES]

Rejected:

```css
:host { color: var(--tone); }
@property --tone { syntax: '<color>'; inherits: false; initial-value: black; }
```

Accepted in a document stylesheet:

```css
@property --tone { syntax: '<color>'; inherits: false; initial-value: black; }
```
