# [NO_DISCRETE_STARTING_STYLE]

`taraz/no-discrete-starting-style` reports `@starting-style` on an element whose transition of `display`, `overlay` or `content-visibility` lacks `allow-discrete`. The element then shows or hides at once, and its starting style never plays. Reference: [transition-behavior](https://developer.mozilla.org/en-US/docs/Web/CSS/transition-behavior).

## [01]-[REPORTS]

Each property of a transition takes the behavior at its position in `transition-behavior`, which repeats when it is shorter. A later `transition` or `all` resets an earlier `transition-behavior`.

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
