# [UI_KIT_AND_CSS]

`effect/ui/kit` accessible components, behavior primitive namespaces, `data-*` styling hooks, and native CSS architecture.

## [01]-[COMPONENTS]

Import components from the `effect/ui/kit` barrel and call each directly in views as `Switch(h, props)`.

| [INDEX] | [CATEGORY]     | [COMPONENTS]                                                                                        |
| :-----: | :------------- | :-------------------------------------------------------------------------------------------------- |
|  [01]   | Actions        | `Button`, `Toggle`, `ToggleGroup`, `Toolbar`                                                        |
|  [02]   | Form fields    | `Form`, `Field`, `Fieldset`, `Input`, `NumberField`, `OTPField`, `FileDrop`                         |
|  [03]   | Selection      | `Checkbox`, `CheckboxGroup`, `RadioGroup`, `Switch`, `Select`, `Combobox`, `Autocomplete`, `Slider` |
|  [04]   | Date and time  | `Calendar`, `RangeCalendar`, `DateField`, `DatePicker`, `TimeField`                                 |
|  [05]   | Overlays       | `Dialog`, `AlertDialog`, `Drawer`, `Popover`, `Tooltip`, `PreviewCard`                              |
|  [06]   | Menus          | `Menu`, `Menubar`, `ContextMenu`, `NavigationMenu`, `NavigationLinks`                               |
|  [07]   | Disclosure     | `Accordion`, `Collapsible`, `Tabs`                                                                  |
|  [08]   | Feedback       | `Progress`, `Meter`, `Toast`, `Toaster`, `Avatar`, `Separator`                                      |
|  [09]   | Collections    | `ScrollArea`, `SortableList`, `SortableGroup`, `VirtualList`, `VirtualGrid`                         |
|  [10]   | Layout context | `DirectionProvider`                                                                                 |

## [02]-[BEHAVIOR_PRIMITIVES]

| [INDEX] | [NAMESPACE]       | [ROLE]                                                                  |
| :-----: | :---------------- | :---------------------------------------------------------------------- |
|  [01]   | `Positioning`     | Floating placement, collision shifts, offsets, and viewport bounds      |
|  [02]   | `Dismissal`       | Escape-key and outside-pointer dismissal stacks for nested layers       |
|  [03]   | `ListNavigation`  | Roving tabindex, arrow-key focus movement, and home/end wrapping        |
|  [04]   | `Typeahead`       | Buffered character matching across menu, listbox, and tree options      |
|  [05]   | `Swipe`           | Directional touch and pointer gesture thresholds for drawers and toasts |
|  [06]   | `VirtualKeyboard` | Visual viewport and on-screen keyboard inset tracking                   |
|  [07]   | `Sortable`        | Keyboard and pointer drag-reorder state machine                         |

## [03]-[DATA_HOOKS_AND_NATIVE_CSS]

`effect/ui/kit` exposes `data-*` slot and state attributes (slot markers, open/closed/starting/ending transitions, checked, indeterminate, pressed, selected, disabled, invalid, required, highlighted, active, dragging, side, align, orientation, dir, swipe, scroll, and calendar states).

- Style components solely via `data-*` selectors inside `@layer` and `@scope` rules; omit class-prop bags and CSS-in-JS helpers
- Declare explicit cascade layers at the stylesheet root (`@layer reset, tokens, kit, app;`) to layer overrides without `!important`
- Define color tokens with `color-scheme: light dark` and `light-dark(oklch(...), oklch(...))` without duplicating theme blocks
- Use logical properties (`inline-size`, `block-size`, `padding-inline`, `margin-block`, `inset-inline-start`) for automatic `DirectionProvider` RTL
- Animate overlays with `@starting-style`, `transition-behavior: allow-discrete`, and native CSS `anchor-name` / `position-anchor` positioning

```css
@layer reset, tokens, kit, app;

@layer tokens {
    :root {
        color-scheme: light dark;
        --bg: light-dark(oklch(0.99 0.004 260), oklch(0.16 0.012 260));
        --ink: light-dark(oklch(0.2 0.015 260), oklch(0.94 0.008 260));
        --accent: light-dark(oklch(0.55 0.19 255), oklch(0.72 0.16 255));
    }
}

@layer kit {
    @scope ([data-slot='switch']) {
        :scope {
            inline-size: 2.5rem;
            block-size: 1.5rem;
            background: var(--bg);
            color: var(--ink);
        }

        :scope[data-checked] {
            background: var(--accent);
        }
    }

    [data-slot='dialog-content'] {
        opacity: 1;
        transition: opacity 150ms ease, display 150ms allow-discrete;

        @starting-style {
            opacity: 0;
        }
    }
}
```
