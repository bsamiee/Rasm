# [NO_LAYOUT_ANIMATION]

`taraz/no-layout-animation` reports transitions and `@keyframes` of properties that lay the page out again in every frame. Reference: [rendering performance](https://web.dev/articles/animations-guide).

## [01]-[REPORTS]

Layouts were counted in Chromium 161 over ten frames of each property that changes smoothly, through `LayoutCount` of `Performance.getMetrics`:

| [INDEX] | [ANIMATED]                                                                       | [BOX, `<svg>`] | [SHAPE IN AN `<svg>`] |
| :-----: | :------------------------------------------------------------------------------- | :------------- | :-------------------- |
|  [01]   | Sizes, insets, margins, padding, border widths, gaps, flex and grid tracks       | Every frame    | None or every frame   |
|  [02]   | Font size, weight and axes, spacing, line height, `text-shadow`                  | Every frame    | Every frame           |
|  [03]   | `x`, `y`, `cx`, `cy`, `r`, `rx`, `ry`, `d`, `stroke-width`                        | Every frame    | Every frame           |
|  [04]   | `translate`, `scale`, `rotate`, `transform`, `offset`, `perspective`             | None           | Every frame           |
|  [05]   | `opacity`, `clip-path`, `filter`, colors, `stroke-dashoffset`                    | None           | None                  |

Discrete properties such as `display` and `position` change once, so they stay unreported. `border` stays unreported too, as its color alone can change.

Rules style a shape when they select an SVG shape element, or when a rule of the same element sets a geometry property such as `cx`. A transition of `all`, written or implied, reports in either case.

The rule reads easing and behavior from the CSS grammar and follows property choices in `if()`. An explicit zero duration turns off interpolation. `interpolate-size` can enable transitions to intrinsic sizes, and a scroll timeline can drive keyframes. Both still incur the cost of the properties they animate.

## [02]-[EXAMPLES]

Rejected:

```css
.panel { transition: height 200ms; }
circle { transition: translate 200ms; }
```

Accepted:

```css
.panel { transition: clip-path 200ms, display 200ms allow-discrete; }
circle { transition: opacity 200ms, fill 200ms; }
svg { transition: translate 200ms; }
```
