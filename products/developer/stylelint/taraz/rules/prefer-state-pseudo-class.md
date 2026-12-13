# [PREFER_STATE_PSEUDO_CLASS]

`taraz/prefer-state-pseudo-class` reports attribute selectors that test an element state a pseudo-class states, and `stylelint --fix` rewrites each one. Reference: [HTML :open](https://html.spec.whatwg.org/multipage/semantics-other.html#selector-open).

## [01]-[REPORTS]

Presence selectors report when every element the compound, its `:is()` or `:where()` list, or the enclosing rule names supports the state:

| [INDEX] | [ATTRIBUTE]  | [PSEUDO]    | [ELEMENTS]                                                                |
| :-----: | :----------- | :---------- | :------------------------------------------------------------------------ |
|  [01]   | `[open]`     | `:open`     | `details`, `dialog`, `select`                                             |
|  [02]   | `[disabled]` | `:disabled` | `button`, `input`, `select`, `textarea`, `fieldset`, `optgroup`, `option` |
|  [03]   | `[checked]`  | `:checked`  | `input`, `option`                                                         |
|  [04]   | `[required]` | `:required` | `input`, `select`, `textarea`                                             |

Selectors naming no element or another element stay unreported. Takes no options.

## [02]-[EXAMPLES]

Rejected:

```css
details[open] > summary { font-weight: 600; }
:is(button, input)[disabled] { opacity: 0.5; }
```

Fixed:

```css
details:open > summary { font-weight: 600; }
:is(button, input):disabled { opacity: 0.5; }
```
