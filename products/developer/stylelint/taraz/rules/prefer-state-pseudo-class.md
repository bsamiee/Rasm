# [PREFER_STATE_PSEUDO_CLASS]

`taraz/prefer-state-pseudo-class` reports attribute selectors with equivalent HTML pseudo-classes. `stylelint --fix` replaces the attribute selector. See [HTML pseudo-classes](https://html.spec.whatwg.org/multipage/semantics-other.html#pseudo-classes).

## [01]-[REPORTS]

Presence selectors report when type selectors in the compound, its `:is()` lists, or the parent rule restrict every match to the listed elements.

| [INDEX] | [ATTRIBUTE]  | [PSEUDO]    | [ELEMENTS]           |
| :-----: | :----------- | :---------- | :------------------- |
|  [01]   | `[open]`     | `:open`     | `details`, `dialog`  |
|  [02]   | `[required]` | `:required` | `select`, `textarea` |

Attributes that match other states stay unreported:
- `[open]` on a `select`, and `[required]` on an `input` whose type ignores it
- `[checked]`, as checkedness changes independently of the attribute
- `[disabled]`, as a control can inherit `:disabled` without the attribute
- Elements of a foreign or unstated namespace (`svg|details`, `*|details`, a default `@namespace` other than HTML)
- Rules inside `@supports selector()`, as they can serve browsers without the pseudo-class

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
