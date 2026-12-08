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
|  [03]   | `ListNavigation`  | Roving tabindex, roving focus, vertical or horizontal arrow movement, Home/End navigation   |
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
- `Theme.toCss` opens with `@layer reset, tokens, base, vendor, components, motion, app;`, third-party stylesheets import into `vendor` below the components overriding them, and an application nests its own layers under `app`
- Take every token from the site's `Theme`: colors from `ColorScheme.toCss` joined through `light-dark()`, space, type, motion, elevation, and stack levels from their rules
- Target `effect/ui/kit` state via `[data-open]`, `[data-disabled]`, `[data-invalid]`, and `[popover]:popover-open` selectors
- Animate enter and exit transitions with `[data-starting-style]`, `[data-ending-style]`, and `@starting-style`
- Write physical layout rules with logical properties (`inline-size`, `block-size`, `margin-inline`, `inset-block`) enforced by Stylelint 18
- Never author `.react-aria-*` selectors (banned in Stylelint) or runtime CSS-in-JS injection

## [05]-[RASM_WEB_UI]

`@rasm/web-ui` provides a theme derived from rules, an overlay layer host awaiting results, and compositions over kit parts (one export per module):

| [INDEX] | [SUBPATH]                          | [EXPORT]                                                                                             |
| :-----: | :--------------------------------- | :--------------------------------------------------------------------------------------------------- |
|  [01]   | `./theme`                          | `Theme` composing scheme, type scale, fonts, space, motion, elevation, stack levels, measure         |
|  [02]   | `virtual:@rasm/web-ui/theme.css`   | Stylesheet `theme.plugin()` serves from `toCss`, imported from the site's browser entry              |
|  [03]   | `./appearance`                     | `Appearance` light, dark, or system preference in a cookie, `Appearance.Root` writing `color-scheme` |
|  [04]   | `./messages`                       | `Messages` built-in strings in en, fa, ar through `Intl`, `Messages.Locale` sharing the locale       |
|  [05]   | `./styles/reset.css`               | `@layer reset` baseline reset with logical box sizing                                                |
|  [06]   | `./styles/base.css`                | `@layer base` `[data-*]`, `[popover]`, and toolbar styles reading theme tokens                       |
|  [07]   | `./overlay/host`                   | `Overlay` stacking kit dialogs, drawers, and popovers in the top layer, toasts with a close          |
|  [08]   | `./overlay/dialog`                 | `Dialog` a view owns: title, description, `body` slot, and a close labelled from `Messages`          |
|  [09]   | `./overlay/popover`                | `Popover` with `trigger` and `body` slots, offset by the registered `--space-3xs`                    |
|  [10]   | `./overlay/tooltip`                | `Tooltip` over a button emitting `Pressed`, with `trigger` and `body` slots                          |
|  [11]   | `./styles/overlay.css`             | `@layer components` scrim, viewport, popup, actions, close, and tooltip on part slots                |
|  [12]   | `./collection/action-menu`         | `ActionMenu.of(item)` menu button over `Menu` emitting `Picked` with the item itself                 |
|  [13]   | `./collection/reorderable`         | `Reorderable.of` headless `SortableList` with selection, block moves, move parts, status, grid keys  |
|  [14]   | `./collection/listbox`             | `Listbox.of(item)` APG listbox over `ListNavigation` and `Typeahead` emitting `Activated`            |
|  [15]   | `./styles/collection.css`          | `@layer components` menu, listbox, option, and sortable rules on kit part attributes                 |
|  [16]   | `./form/field`                     | `Field` labelled text control with errors, `Field.Focus` focusing the field at an issue path         |
|  [17]   | `./form/error-summary`             | `ErrorSummary` GOV.UK summary of a `SchemaIssue`, `lines` and `at` reading its messages              |
|  [18]   | `./form/choice`                    | `Choice.of(value)` single choice over native radios in a fieldset, or a native select with `control` |
|  [19]   | `./styles/form.css`                | `@layer components` field, choice, select, and error summary rules on part attributes                |
|  [20]   | `./navigation/app-shell`           | `AppShell` header, main, and footer slots, a sticky header, and its own `SkipLink`                   |
|  [21]   | `./navigation/section-nav`         | `SectionNav` in-page links marking the section scrolling settles on with `aria-current`              |
|  [22]   | `./navigation/skip-link`           | `SkipLink` to a target id, labelled from `Messages`                                                  |
|  [23]   | `./styles/navigation.css`          | `@layer components` skip link, app shell, and section navigation rules                               |
|  [24]   | `./styles/layout.css`              | `@layer components` stack, cluster, sidebar, switcher, and grid sized from `--measure`               |
|  [25]   | `./display/icon`                   | `Icon` drawing a Lucide `IconNode` or an iconography `SpriteSymbol` at `1em` of its text             |
|  [26]   | `./display/badge`                  | `Badge` labelling a status in a `neutral`, `accent`, `success`, `warning`, or `danger` tone          |
|  [27]   | `./display/avatar`                 | `Avatar` over kit `Avatar`, named by `name`, falling back to locale-segmented initials               |
|  [28]   | `./display/progress`               | `Progress` over kit `Progress`, `Progress.Meter` over kit `Meter`, one labelled bar                  |
|  [29]   | `./display/skeleton`               | `Skeleton` headless `root` part hiding a placeholder element while `loading`                         |
|  [30]   | `./styles/display.css`             | `@layer components` icon, badge, avatar, progress, and skeleton rules on part attributes             |
|  [31]   | `./interaction/viewport`           | `Viewport` headless zoom about the pinch point, pan bounded by frame and content, key rows           |
|  [32]   | `./interaction/spatial-navigation` | `SpatialNavigation` headless APG layout grid: css-nav-1 moves, cells entered with Enter or F2        |
|  [33]   | `./interaction/carousel`           | `Carousel` headless scroll-snap slides with a `scrollend` status and `Messages` labels               |
|  [34]   | `./styles/interaction.css`         | `@layer components` viewport frame, carousel viewport and slide rules on part attributes             |

Theme and overlay rules:
- `Theme` runs where the site's Vite config runs, as its engines (colorjs, HarfBuzz, ICU, motion springs) stay out of browser bundles
- `theme.plugin()` prepends the theme's `@custom-media` rules to every stylesheet and lowers them through `postcss-custom-media`
- Components read the theme through the cascade, a registered `<length>` or `<time>` token resolving through `getComputedStyle` where a script needs a number
- `Overlay.open` awaits an `Option` of the result, `none` when the layer is dismissed; `Overlay.Confirm`, `Prompt`, and `Choose` are `Command.Service`s over it
- Every overlay takes kit's manual popover with `inert`, so toasts stay live above a modal, which native `showModal` would make inert
- `Overlay.page` mounts the host in a shadow root on a page Effect UI doesn't own
- `Dialog`, `Popover`, and `Tooltip` take `open` as a prop and emit the kit's requests, for an overlay that belongs to its view rather than awaiting a result
- `Reorderable` `move`, `moveTo`, and `position` parts move the selection without dragging (WCAG 2.2 SC 2.5.7), announced in `status`
