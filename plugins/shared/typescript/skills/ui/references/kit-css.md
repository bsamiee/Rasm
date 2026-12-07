# [UI_KIT_AND_CSS]

`effect/ui/kit` accessible components, behavior primitive namespaces, `data-*` styling hooks, and native CSS architecture.

## [01]-[COMPONENTS]

Import components from the `effect/ui/kit` barrel. Controls use single-builder (`Button`), stateless parts-builder (`Switch(h, { props, onToggle, view: (parts) => ... })` wrapping `parts.root(h.button)` and `parts.thumb(h.span)`), or keyed stateful parts-builder (`Dialog` with `parts.{trigger,portal,backdrop,viewport,popup}` and `holdExit`).

| [INDEX] | [CATEGORY]     | [COMPONENTS]                                                                                        |
| :-----: | :------------- | :-------------------------------------------------------------------------------------------------- |
|  [01]   | Actions        | `Button`, `Toggle`, `ToggleGroup`, `Toolbar`                                                        |
|  [02]   | Form fields    | `Form`, `Field`, `Fieldset`, `Input`, `NumberField`, `OTPField`, `FileDrop`                         |
|  [03]   | Selection      | `Checkbox`, `CheckboxGroup`, `RadioGroup`, `Switch`, `Select`, `Combobox`, `Autocomplete`, `Slider` |
|  [04]   | Date and time  | `Calendar`, `RangeCalendar`, `DateField`, `DatePicker`, `TimeField`                                 |
|  [05]   | Overlays       | `Dialog`, `AlertDialog`, `Drawer`, `Popover`, `Tooltip`, `PreviewCard`                              |
|  [06]   | Menus          | `Menu`, `Menubar`, `ContextMenu`, `NavigationMenu`, `NavigationLinks`                               |
|  [07]   | Disclosure     | `Accordion`, `Collapsible`, `Tabs`                                                                  |
|  [08]   | Feedback       | `Progress`, `Meter`, `ToastProvider`, `Toaster`, `ToasterRelay`, `Avatar`, `Separator`              |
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

Kit components emit state attributes (`data-checked`, `data-unchecked`, `data-open`, `data-closed`, `data-starting-style`, `data-ending-style`, `data-disabled`, `data-readonly`, `data-required`, `data-invalid`, `data-highlighted`, `data-selected`, `data-pressed`, `data-direction`) and never emit `data-slot`.

- Attach part hooks (`parts.popup(h.div.attr('data-dialog-popup', ''))`) and pair them with kit state attributes inside `@layer` and `@scope`
- Declare explicit cascade layers (`@layer reset, tokens, kit, app;`) to layer overrides without `!important` or class-prop bags
- Define color tokens with `color-scheme: light dark` and `light-dark(oklch(...), oklch(...))` without duplicating theme blocks
- Use logical properties (`inline-size`, `block-size`, `padding-inline`, `margin-block`, `inset-inline-start`) for RTL layouts
- `DirectionProvider` adjusts kit keyboard navigation only without setting DOM `dir`; set DOM `dir` via `HtmlHead.dir('rtl')` or `.attr('dir', ...)`
- Animate overlays via `[data-starting-style]`, `[data-ending-style]`, `Dialog` `holdExit`, `@starting-style`, and `anchor-name` / `position-anchor`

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
    @scope ([data-switch]) {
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

    [data-dialog-popup] {
        opacity: 1;
        transition: opacity 150ms ease, display 150ms allow-discrete;
    }

    [data-dialog-popup][data-starting-style],
    [data-dialog-popup][data-ending-style] {
        opacity: 0;
    }
}
```
