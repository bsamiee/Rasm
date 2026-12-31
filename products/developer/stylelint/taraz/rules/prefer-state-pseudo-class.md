# [PREFER_STATE_PSEUDO_CLASS]

`taraz/prefer-state-pseudo-class` reports attribute selectors with equivalent HTML pseudo-classes. `stylelint --fix` replaces the attribute selector. Reference: [HTML pseudo-classes](https://html.spec.whatwg.org/multipage/semantics-other.html#pseudo-classes).

## [01]-[REPORTS]

Presence selectors report when type selectors in the compound, its `:is()` lists, or the parent rule restrict every match to the listed elements.

| [INDEX] | [ATTRIBUTE]  | [PSEUDO]    | [ELEMENTS]           |
| :-----: | :----------- | :---------- | :------------------- |
|  [01]   | `[open]`     | `:open`     | `details`, `dialog`  |
|  [02]   | `[required]` | `:required` | `select`, `textarea` |

Other selectors stay unreported:
- `[open]` on `select` and `[required]` on `input` — semantics differ for `select` and some input types
- `[checked]` — checkedness changes independently of the attribute
- `[disabled]` — controls can inherit `:disabled` without the attribute
- Foreign or unstated namespaces (`svg|details`, `*|details`, non-HTML default `@namespace`) — non-HTML elements lack HTML state semantics
- Rules inside `@supports selector()` — fallback rules for browsers without the pseudo-class

## [02]-[EXAMPLES]

Rejected:

```css
details[open] > summary { font-weight: 600; }
:is(select, textarea)[required] { outline-width: 2px; }
```

Fixed:

```css
details:open > summary { font-weight: 600; }
:is(select, textarea):required { outline-width: 2px; }
```
