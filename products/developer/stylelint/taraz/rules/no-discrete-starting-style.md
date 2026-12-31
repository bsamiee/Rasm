# [NO_DISCRETE_STARTING_STYLE]

`taraz/no-discrete-starting-style` reports `@starting-style` on an element whose transition of `display`, `overlay` or `content-visibility` lacks `allow-discrete`. That property changes immediately. Other properties such as opacity can still transition from the [starting style](https://drafts.csswg.org/css-transitions-2/#defining-before-change-style).

## [01]-[REPORTS]

The rule examines each target separately. The [last matching transition](https://drafts.csswg.org/css-transitions-1/#transition-property-property) takes the behavior at its position in `transition-behavior`, which repeats when it is shorter. A later `transition` or `all` resets an earlier `transition-behavior`.

## [02]-[EXAMPLES]

Rejected:

```css
.dialog {
    transition: display 200ms, opacity 200ms;
    @starting-style { opacity: 0; }
}
```

Accepted:

```css
.dialog {
    transition: display 200ms allow-discrete, opacity 200ms;
    @starting-style { opacity: 0; }
}
```
