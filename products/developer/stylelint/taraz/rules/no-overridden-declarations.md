# [NO_OVERRIDDEN_DECLARATIONS]

`taraz/no-overridden-declarations` reports declarations that a later declaration always replaces. It covers the cases `declaration-block-no-shorthand-property-overrides` leaves out. [Shorthand properties](https://drafts.csswg.org/css-cascade-5/#shorthand).

## [01]-[REPORTS]

Longhands report when a later shorthand of the same block resets them, however deep the shorthand expands. `border-block` resets `border-block-start-color` two steps down, `transition` resets `transition-behavior`, and `rule` resets the color, style and width of `column-rule` and `row-rule`. Pairs the core rule reports stay with it.

A browser case in the repository asks Chromium which longhands each of its shorthands resets, and holds both rules to one report for each pair.

Declarations inside `@starting-style` report when a later rule with the same selector sets the same property under no narrower condition. `@starting-style` adds no specificity, so the later value wins and the transition never starts.

A later sibling definition of the same kind and name replaces an earlier `@counter-style`, `@custom-media`, `@font-palette-values`, `@function`, `@keyframes`, `@mixin`, `@position-try` or `@property`. [Keyframe names](https://drafts.csswg.org/css-animations-1/#keyframes) preserve case across quoted strings, identifiers and CSS escapes. [Functions](https://drafts.csswg.org/css-mixins-1/#defining-custom-functions) compete by name even when their parameters differ. Separate conditional blocks can supply independent definitions.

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
