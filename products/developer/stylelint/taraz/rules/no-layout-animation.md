# [NO_LAYOUT_ANIMATION]

`taraz/no-layout-animation` reports transitions and `@keyframes` of properties that lay the page out again in every frame. Reference: [rendering performance](https://web.dev/articles/animations-guide).

## [01]-[REPORTS]

Layouts were counted in Chromium 161 over 10 frames of each property that changes smoothly, through `LayoutCount` of `Performance.getMetrics`. Boxes include `<svg>` itself; shapes sit inside `<svg>`:

| [INDEX] | [ANIMATED]                                                                 | [BOX]       | [SHAPE]             |
| :-----: | :------------------------------------------------------------------------- | :---------- | :------------------ |
|  [01]   | Sizes, insets, margins, padding, border widths, gaps, flex and grid tracks | Every frame | None or every frame |
|  [02]   | Font size, weight and axes, spacing, line height, `text-shadow`            | Every frame | Every frame         |
|  [03]   | `x`, `y`, `cx`, `cy`, `r`, `rx`, `ry`, `d`, `stroke-width`                 | Every frame | Every frame         |
|  [04]   | `translate`, `scale`, `rotate`, `transform`, `offset`, `perspective`       | None        | Every frame         |
|  [05]   | `opacity`, `clip-path`, `filter`, colors, `stroke-dashoffset`              | None        | None                |

Discrete properties (`display`, `position`) change once and stay unreported. `border` can change color alone and stays unreported.

Rules style a shape when selecting an SVG shape element, or when another rule for the same element sets a geometry property (`cx`). Written or implied transitions of `all` report in either case.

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
