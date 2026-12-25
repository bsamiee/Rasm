# [NO_SHADOW_ROOT_AT_PROPERTY]

`taraz/no-shadow-root-at-property` reports `@property` in the stylesheet of a shadow root, where browsers ignore it. Reference: [@property](https://developer.mozilla.org/en-US/docs/Web/CSS/@property).

## [01]-[REPORTS]

A sheet styles a shadow root when it selects `:host`, `:host-context()` or `::slotted()`. Sheets that also select `:root` serve the document and stay unreported.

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

Accepted in a stylesheet of the document:

```css
@property --tone { syntax: '<color>'; inherits: false; initial-value: black; }
```
