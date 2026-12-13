# [BLINK_COMPOSITOR_TRAPS]

`taraz/blink-compositor-traps` reports CSS that Blink composites wrong or ignores, one option per case. Reference: [backdrop-filter](https://developer.mozilla.org/en-US/docs/Web/CSS/backdrop-filter).

## [01]-[REPORTS]

Cases, each named by its option:
- `nestedBackdropFilter` -> `backdrop-filter` under an enclosing rule that isolates a group, so the blur reads the group in place of the page
- `shadowRootAtProperty` -> `@property` in a Shadow DOM stylesheet (`:host`, `::slotted`), which Blink ignores or registers document-wide
- `unboundedFieldSizing` -> `field-sizing: content` with no definite size or maximum size on the element, so a field grows without limit
- `startingStyleDiscrete` -> `@starting-style` on an element transitioning `display`, `overlay`, or `content-visibility` without `allow-discrete`
- `scrollStateWithoutContainer` -> unnamed `@container scroll-state()` query with no `container-type: scroll-state` in reach

Isolating declarations are `filter`, `mask`, `clip-path`, `mix-blend-mode`, `opacity` below 1, opacity fades, and `will-change` or `contain` layer hints. On a `::before` or `::after` pseudo-element of the enclosing rule, they leave the blur unreported.

Reach covers the stylesheet and its Stylelint `referenceFiles`.

## [02]-[OPTIONS]

| [INDEX] | [OPTION]                      | [VALUE]                                                                        | [DEFAULT] |
| :-----: | :---------------------------- | :----------------------------------------------------------------------------- | :-------- |
|  [01]   | `nestedBackdropFilter`        | Boolean                                                                        | `true`    |
|  [02]   | `shadowRootAtProperty`        | Boolean                                                                        | `true`    |
|  [03]   | `unboundedFieldSizing`        | Boolean                                                                        | `true`    |
|  [04]   | `startingStyleDiscrete`       | Boolean                                                                        | `true`    |
|  [05]   | `scrollStateWithoutContainer` | Boolean                                                                        | `true`    |
|  [06]   | `allowSharedSheets`           | Path patterns (`/pattern/flags` or literal) exempt from `shadowRootAtProperty` | `[]`      |

## [03]-[EXAMPLES]

Rejected:

```css
.panel {
    opacity: 0.9;
    .chip { backdrop-filter: blur(6px); }
}
textarea { field-sizing: content; }
```

Accepted:

```css
.panel {
    &::before { opacity: 0.9; }
    .chip { backdrop-filter: blur(6px); }
}
textarea { field-sizing: content; max-inline-size: 40ch; }
```
