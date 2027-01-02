# [UI_KIT_AND_CSS]

Kit components own behavior and accessibility, and a consumer owns markup and style.

## [01]-[COMPONENTS]

Each component hands its parts to `view`, and each part takes a builder and returns it with ids, ARIA, and state applied:

```ts
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Dialog, Switch } from 'effect/ui/kit';

const SettingsMessage = UiSchema.TaggedEnum({ Asked: { open: Schema.Boolean }, Toggled: { checked: Schema.Boolean } });

const Settings = Html.component({
    name: 'Settings',
    model: Schema.Struct({ open: Schema.Boolean, alerts: Schema.Boolean }),
    message: SettingsMessage,
}).make({
    init: () => ({ open: false, alerts: true }),
    update: {
        Asked: ($, { open }) => $.evolve({ open }),
        Toggled: ($, { checked }) => $.evolve({ alerts: checked }),
    },
    view: (h, { alerts, open }) =>
        Dialog(h, {
            props: { open },
            onEmit: {
                RequestedOpen: () => SettingsMessage.Asked({ open: true }),
                RequestedClose: () => SettingsMessage.Asked({ open: false }),
                Settled: () => undefined,
            },
            view: (dialog) =>
                h.div(
                    dialog.trigger(h.button).children('Settings'),
                    dialog.portal(h.div)?.children(
                        dialog.viewport(h.div.class('viewport')).children(
                            dialog.popup(h.div.class('popup')).children(
                                dialog.title(h.h2).children('Settings'),
                                Switch(h, {
                                    props: { checked: alerts },
                                    onToggle: SettingsMessage.Toggled,
                                    view: (parts) =>
                                        h.label(parts.root(h.button.class('switch')).children(parts.thumb(h.span.class('thumb'))), 'Alerts'),
                                }),
                            ),
                        ),
                    ),
                ),
        }),
});
```

- Open, checked, and selected values stay in the consumer's model, so `update` can refuse a request
- `Settled` reports a finished exit transition, and `holdExit` keeps a closed popup shown for an exit a script animates

Barrel `effect/ui/kit` holds each component:

| [INDEX] | [CATEGORY]    | [COMPONENTS]                                                                                        |
| :-----: | :------------ | :-------------------------------------------------------------------------------------------------- |
|  [01]   | Actions       | `Button`, `Toggle`, `ToggleGroup`, `Toolbar`                                                        |
|  [02]   | Form fields   | `Form`, `Field`, `Fieldset`, `Input`, `NumberField`, `OTPField`, `FileDrop`                         |
|  [03]   | Selection     | `Checkbox`, `CheckboxGroup`, `RadioGroup`, `Switch`, `Select`, `Combobox`, `Autocomplete`, `Slider` |
|  [04]   | Date and time | `Calendar`, `RangeCalendar`, `DateField`, `DatePicker`, `TimeField`                                 |
|  [05]   | Overlays      | `Dialog`, `AlertDialog`, `Drawer`, `Popover`, `Tooltip`, `PreviewCard`                              |
|  [06]   | Menus         | `Menu`, `Menubar`, `ContextMenu`, `NavigationMenu`, `NavigationLinks`                               |
|  [07]   | Disclosure    | `Accordion`, `Collapsible`, `Tabs`                                                                  |
|  [08]   | Feedback      | `Progress`, `Meter`, `ToastProvider`, `Toaster`, `ToasterRelay`, `Avatar`, `Separator`              |
|  [09]   | Collections   | `ScrollArea`, `SortableList`, `SortableGroup`, `VirtualList`, `VirtualGrid`                         |
|  [10]   | Context       | `DirectionProvider`                                                                                 |

## [02]-[BEHAVIOR_PRIMITIVES]

Custom controls take the same behavior from these namespaces, and join kit overlays in one dismissal stack:

| [INDEX] | [NAMESPACE]       | [BEHAVIOR]                                                 |
| :-----: | :---------------- | :--------------------------------------------------------- |
|  [01]   | `Positioning`     | Placement beside an element, collision shifts, and offsets |
|  [02]   | `Dismissal`       | Escape and outside presses, heard by the topmost layer     |
|  [03]   | `ListNavigation`  | Roving focus over arrow, Home, and End keys                |
|  [04]   | `Typeahead`       | Item match from typed characters                           |
|  [05]   | `Swipe`           | Directional drag with a dismissal threshold                |
|  [06]   | `VirtualKeyboard` | Space an on-screen keyboard covers                         |
|  [07]   | `Sortable`        | Reorder by pointer or keyboard                             |

## [03]-[DATA_HOOKS_AND_NATIVE_CSS]

Parts expose state as `data-*` attributes, and styles select them inside named cascade layers:

```css
@layer reset, tokens, kit, app;

@layer tokens {
    :root {
        color-scheme: light dark;
        --surface: light-dark(oklch(0.99 0.004 260), oklch(0.16 0.012 260));
        --track: light-dark(oklch(0.86 0.01 260), oklch(0.34 0.015 260));
        --accent: light-dark(oklch(0.55 0.19 255), oklch(0.72 0.16 255));
    }
}

@layer kit {
    .viewport {
        position: fixed;
        inset: 0;
        display: grid;
        place-items: center;
    }

    .popup {
        background: var(--surface);
        transition: opacity 150ms;

        &:is([data-starting-style], [data-ending-style]) {
            opacity: 0;
        }
    }

    @scope (.switch) {
        :scope {
            inline-size: 2.5rem;
            background: var(--track);
        }

        :scope[data-checked] {
            background: var(--accent);
        }
    }
}
```

Each attribute is present while its state holds:

| [INDEX] | [ATTRIBUTES]                                                      | [STATE]                                     |
| :-----: | :---------------------------------------------------------------- | :------------------------------------------ |
|  [01]   | `data-open`, `data-closed`, `data-popup-open`                     | Popup, and the trigger that opened it       |
|  [02]   | `data-starting-style`, `data-ending-style`                        | First frame of an entry, and a running exit |
|  [03]   | `data-side`, `data-align`                                         | Placement after collision shifts            |
|  [04]   | `data-checked`, `data-unchecked`, `data-pressed`, `data-selected` | Value of a control or option                |
|  [05]   | `data-highlighted`                                                | Item keyboard or pointer rests on           |
|  [06]   | `data-disabled`, `data-readonly`, `data-required`, `data-invalid` | Field constraints and validation            |

- Positioned popups read `--anchor-width`, `--available-height`, and `--transform-origin`
- Logical properties follow the `dir` that `HtmlHead.dir` or an element's `dir` sets
- `DirectionProvider` gives that direction to kit keyboard behavior, and its `view` writes `dir` on the region
- `@media (prefers-reduced-motion: no-preference)` holds transitions that move or scale
