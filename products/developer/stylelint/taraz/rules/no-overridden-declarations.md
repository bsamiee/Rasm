# [NO_OVERRIDDEN_DECLARATIONS]

`taraz/no-overridden-declarations` reports declarations that a later declaration always replaces. It covers the cases `declaration-block-no-shorthand-property-overrides` leaves out. Reference: [reset-only sub-properties](https://drafts.csswg.org/css-cascade-5/#reset-only-sub-property).

## [01]-[REPORTS]

Longhands report when a later shorthand of the same block resets them:

| [INDEX] | [SHORTHAND]                        | [RESETS]                                                      |
| :-----: | :--------------------------------- | :------------------------------------------------------------ |
|  [01]   | `animation`                        | `animation-timeline`, `animation-range`, its start and end    |
|  [02]   | `animation-range`                  | `animation-range-start`, `animation-range-end`                |
|  [03]   | `columns`                          | `column-height`, `column-wrap`                                |
|  [04]   | `container`                        | `container-name`, `container-type`                            |
|  [05]   | `offset`                           | `offset-anchor`, `-distance`, `-path`, `-position`, `-rotate` |
|  [06]   | `position-try`                     | `position-try-fallbacks`, `position-try-order`                |
|  [07]   | `scroll-timeline`, `view-timeline` | Their `-axis`, `-name`, and `view-timeline-inset`             |
|  [08]   | `text-box`                         | `text-box-edge`, `text-box-trim`                              |
|  [09]   | `text-wrap`                        | `text-wrap-mode`, `text-wrap-style`                           |
|  [10]   | `transition`                       | `transition-behavior`                                         |
|  [11]   | `white-space`                      | `text-wrap-mode`, `white-space-collapse`                      |

Declarations inside `@starting-style` report when a later rule with the same selector sets the same property under no narrower condition. `@starting-style` adds no specificity, so the later value wins and the transition never starts.

Definitions with a name report when a later one of the same name sits beside them, as the later one replaces the whole definition: `@counter-style`, `@custom-media`, `@font-palette-values`, `@keyframes`, `@position-try` and `@property`. A definition under `@media` or `@supports` stays unreported, as it replaces the other only while its condition holds.

Declarations marked `!important` report only before another `!important` one.

Reports carry no fix. Moving the declaration turns on an effect the page renders without today, and deleting it drops the effect its author asked for.

## [02]-[EXAMPLES]

Rejected:

```css
.menu {
    @starting-style { opacity: 0; }
    opacity: 1;
    transition-behavior: allow-discrete;
    transition: opacity 200ms, display 200ms;
}
```

Accepted:

```css
.menu {
    opacity: 1;
    transition: opacity 200ms, display 200ms;
    transition-behavior: allow-discrete;
    @starting-style { opacity: 0; }
}
```
