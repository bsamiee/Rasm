# [PREFER_STATE_PSEUDO_CLASS]

`taraz/prefer-state-pseudo-class` reports attribute selectors with equivalent HTML pseudo-classes. `stylelint --fix` replaces the attribute selector. See [HTML pseudo-classes](https://html.spec.whatwg.org/multipage/semantics-other.html#pseudo-classes).

## [01]-[REPORTS]

Presence selectors report when the compound or nesting restricts every match to the listed elements in the HTML namespace. Declare the namespace as the stylesheet default or name it on the type selector.

| [INDEX] | [ATTRIBUTE]  | [PSEUDO]    | [ELEMENTS]           |
| :-----: | :----------- | :---------- | :------------------- |
|  [01]   | `[open]`     | `:open`     | `details`, `dialog`  |
|  [02]   | `[required]` | `:required` | `select`, `textarea` |

Checkedness can change independently of `[checked]`. Controls without a `[disabled]` attribute can inherit `:disabled`.

## [02]-[EXAMPLES]

```css
@namespace "http://www.w3.org/1999/xhtml";

details[open] > summary { font-weight: 600; }
:is(select, textarea)[required] { outline-width: 2px; }
```

```css
@namespace "http://www.w3.org/1999/xhtml";

details:open > summary { font-weight: 600; }
:is(select, textarea):required { outline-width: 2px; }
```
