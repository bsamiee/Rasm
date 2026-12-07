# [EFFECT_UI_KIT]

Unstyled accessible HTML components, interaction primitives, `data-*` state hooks, CSS cascade rules, and `@rasm/web-ui` compositions over `effect/ui/kit` 4.2.1.

## [01]-[COMPONENT_CATALOG]

`effect/ui/kit` exports 57 modules: 50 unstyled components (exported by component name, callable as `Switch(h, props)`) and 7 behavior primitives (exported as namespaces):

| [INDEX] | [CATEGORY]     | [COMPONENTS]                                                                               |
| :-----: | :------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Actions        | `Button`, `Toggle`, `ToggleGroup`, `Toolbar`                                               |
|  [02]   | Overlays       | `Dialog`, `AlertDialog`, `Drawer`, `Popover`, `PreviewCard`, `Tooltip`, `Toast`, `Toaster` |
|  [03]   | Menus          | `Menu`, `ContextMenu`, `Menubar`, `NavigationLinks`, `NavigationMenu`                      |
|  [04]   | Selection      | `Select`, `Combobox`, `Autocomplete`, `Checkbox`, `CheckboxGroup`, `RadioGroup`, `Switch`  |
|  [05]   | Forms          | `Form`, `Field`, `Fieldset`, `Input`, `NumberField`, `OTPField`, `Slider`, `FileDrop`      |
|  [06]   | Dates and time | `Calendar`, `RangeCalendar`, `DateField`, `DatePicker`, `TimeField`                        |
|  [07]   | Disclosure     | `Accordion`, `Collapsible`, `Tabs`                                                         |
|  [08]   | Display        | `Avatar`, `Meter`, `Progress`, `ScrollArea`, `Separator`, `DirectionProvider`              |
|  [09]   | Ordering       | `SortableGroup`, `SortableList`                                                            |
|  [10]   | Virtualization | `VirtualList`, `VirtualGrid`                                                               |

Subpath imports match barrel exports (`effect/ui/kit/Dialog` equals `Dialog` from `effect/ui/kit`):
- `Dialog`, `AlertDialog`, `Drawer`, `Popover`, `Menu`, `Select`, and `Combobox` manage focus trapping, top-layer popovers, and ARIA roles
- `Toast` and `Toaster` manage queued status notifications with swipe dismissal and pause-on-hover timers
- `Form` and `Field` coordinate schema validation, error announcements, dirty/touched state, and invalid focus jumps
- `SortableGroup` and `SortableList` coordinate keyboard and pointer reordering over `Sortable` with live drag-over and drop-position hooks
- `VirtualList` and `VirtualGrid` window large datasets using `effect/ui` `Virtualizer` with spacer and viewport state attributes

## [02]-[BEHAVIOR_PRIMITIVES]

Behavior primitives export namespaces from `effect/ui/kit` for building custom interactive widgets:

| [INDEX] | [PRIMITIVE]       | [ROLE]                                                                                      |
| :-----: | :---------------- | :------------------------------------------------------------------------------------------ |
|  [01]   | `Positioning`     | Floating element placement, anchor flip, shift, overflow detection, and `data-side`/`align` |
|  [02]   | `Dismissal`       | Escape key, outside pointer press, and nested overlay stack dismissal coordination          |
|  [03]   | `ListNavigation`  | Roving tabindex, roving focus, vertical/horizontal/grid arrow movement, Home/End navigation |
|  [04]   | `Typeahead`       | Buffered prefix matching over list items during rapid keystrokes                            |
|  [05]   | `Swipe`           | Directional touch/pointer drag tracking and dismiss velocity thresholds for drawers/toasts  |
|  [06]   | `VirtualKeyboard` | On-screen keyboard viewport occlusion tracking via Visual Viewport API                      |
|  [07]   | `Sortable`        | Shared drag state, pointer/keyboard reorder math, and cross-container transfer protocol     |

## [03]-[STATE_HOOKS]

`effect/ui/kit` exposes 136 `data-*` state and slot attributes for zero-JS CSS styling:

| [INDEX] | [GROUP]       | [ATTRIBUTES]                                                                                                |
| :-----: | :------------ | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Visibility    | `data-open`, `data-closed`, `data-visible`, `data-hidden`, `data-starting-style`, `data-ending-style`       |
|  [02]   | Interaction   | `data-active`, `data-inactive`, `data-focused`, `data-focusable`, `data-hovering`, `data-highlighted`       |
|  [03]   | Selection     | `data-checked`, `data-unchecked`, `data-indeterminate`, `data-selected`, `data-pressed`, `data-current`     |
|  [04]   | Form state    | `data-valid`, `data-invalid`, `data-dirty`, `data-touched`, `data-filled`, `data-empty`, `data-required`    |
|  [05]   | Constraints   | `data-disabled`, `data-readonly`, `data-multiple`, `data-limited`, `data-unavailable`, `data-placeholder`   |
|  [06]   | Placement     | `data-side`, `data-align`, `data-popup-side`, `data-orientation`, `data-direction`, `data-anchor-hidden`    |
|  [07]   | Nesting       | `data-nested`, `data-nested-dialog-open`, `data-nested-drawer-open`, `data-has-submenu-open`, `data-behind` |
|  [08]   | Motion        | `data-transitioning`, `data-instant`, `data-swiping`, `data-swipe-direction`, `data-swipe-dismiss`          |
|  [09]   | Drag and sort | `data-dragging`, `data-drag-over`, `data-drop-target`, `data-drop-position`, `data-moving`                  |
|  [10]   | Scroll        | `data-scrolling`, `data-scrubbing`, `data-has-overflow-x`, `data-has-overflow-y`, `data-overflow-*-*`       |
|  [11]   | Calendar      | `data-today`, `data-outside-month`, `data-in-range`, `data-range-start`, `data-range-end`                   |
|  [12]   | Part slots    | `data-dialog-*`, `data-drawer-*`, `data-menu-*`, `data-combobox-*`, `data-select-*`, `data-virtual-*`       |

## [04]-[CSS_CONTRACT]

Rasm styles `effect/ui/kit` exclusively with native CSS cascade layers, `@scope`, `oklch()`, `light-dark()`, and logical properties:
- Declare `@layer reset, tokens, base, vendor, components, editor;` at application entry so `@rasm/web-ui` layers never beat component styles
- Define semantic color tokens with `color-scheme: light dark` and `light-dark(oklch(...), oklch(...))`
- Target `effect/ui/kit` state via `[data-open]`, `[data-disabled]`, `[data-invalid]`, and `[popover]:popover-open` selectors
- Animate enter and exit transitions with `[data-starting-style]`, `[data-ending-style]`, and `@starting-style`
- Write physical layout rules with logical properties (`inline-size`, `block-size`, `margin-inline`, `inset-block`) enforced by Stylelint 18
- Never author `.react-aria-*` selectors (banned in Stylelint) or runtime CSS-in-JS injection

## [05]-[RASM_WEB_UI]

`@rasm/web-ui` provides shared CSS tokens, icons, schema validation, interaction patterns, and accessibility test helpers (one export per module, zero 1-to-1 kit wrappers):

| [INDEX] | [SUBPATH]                      | [EXPORT]                                                                                     |
| :-----: | :----------------------------- | :------------------------------------------------------------------------------------------- |
|  [01]   | `./styles/reset.css`           | `@layer reset` baseline reset with logical box sizing                                        |
|  [02]   | `./styles/tokens.css`          | `@layer tokens` OKLCH `light-dark()` semantic palette, spacing, and typography tokens        |
|  [03]   | `./styles/kit.css`             | `@layer base` styling for `effect/ui/kit` `[data-*]` states and `[popover]` overlays         |
|  [04]   | `./styles/theme`               | `WebTheme` deriving `ColorScheme` CSS variables, layers, head styles, and style elements     |
|  [05]   | `./icons/lucide`               | `Lucide` converting `lucide` `IconNode` tuples directly to `effect/ui/html` `h.svg(...)`     |
|  [06]   | `./icons/sprite`               | `SpriteIcon` rendering `<svg><use href="..."></use></svg>` sprite references with ARIA attrs |
|  [07]   | `./validation/schema`          | `SchemaValidation` (`lines`, `fieldErrors`, `rule`, `focusFirstInvalid`, `summary`)          |
|  [08]   | `./interaction/confirm-dialog` | `ConfirmDialog` over `kit.AlertDialog` setting `initialFocus` on Cancel                      |
|  [09]   | `./interaction/action-menu`    | `ActionMenu` stateful `kit.Menu` trigger emitting typed pick events                          |
|  [10]   | `./interaction/reorderable`    | `Reorderable` composing multi-select, bulk actions, `kit.SortableList`, and Move menu        |
|  [11]   | `./interaction/observer`       | `InView` (`Mount.makeStream` over `HtmlMount.onScreen` intersection observer)                |
|  [12]   | `./testing/html-validate`      | `HtmlValidation` SSR markup assertions with lazy Vitest matcher registration                 |
|  [13]   | `./testing/axe`                | `Accessibility` browser WCAG 2.2 AA audit helper over `axe-core`                             |
