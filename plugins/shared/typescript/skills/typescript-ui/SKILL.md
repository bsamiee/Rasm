---
name: typescript-ui
description: Use when building Model-View-Update interfaces with effect/ui, HTML SSR and hydration, effect/ui/kit components and CSS, effect/reactivity atoms, OpenTUI terminal interfaces, or @effect/ui-devtools.
---

# [TYPESCRIPT_UI]

Browser, server, and terminal interfaces as pure functions of their state.

Use `typescript:typescript-coding` for Effect and Schema patterns, `typescript:transport` for contracts, `typescript:typescript-testing` for interface tests, and `typescript:typescript-debugging` for running programs.

[REFERENCES]:
- [01]-[MVU](references/mvu.md): Components, commands, shared state, queries, and routes
- [02]-[HTML_SSR](references/html-ssr.md): Server rendering, hydration, nonces, and browser effects
- [03]-[KIT_CSS](references/kit-css.md): Accessible components and their styling
- [04]-[REACTIVITY](references/reactivity.md): Atoms and their bridge to components
- [05]-[OPENTUI_AND_DEVTOOLS](references/opentui-and-devtools.md): Terminal applications and DevTools setup

## [01]-[STATE_SELECTION]

State belongs to its narrowest reader, and its mechanism decides how a server render passes it on:

| [INDEX] | [STATE]                 | [MECHANISM]                      | [HYDRATION]                                          |
| :-----: | :---------------------- | :------------------------------- | :--------------------------------------------------- |
|  [01]   | One component           | `model` Schema                   | Encoded model of each instance                       |
|  [02]   | One subtree             | `shares`, `reads`, and `$.send`  | Provider model and its collected reports             |
|  [03]   | Remote data             | `Query`, `UiHttpApi`, `UiRpc`    | Settled entries                                      |
|  [04]   | Graph of derived values | `effect/reactivity` and `UiAtom` | `Hydration` of its registry, or root props           |
|  [05]   | Address and history     | `Route`, `Router`, `RouterStack` | `Router.props` of the same URL on server and browser |

## [02]-[HOST_BOUNDARY]

Components stay host-neutral until they need an element of one host:

| [INDEX] | [TARGET]              | [PACKAGE]             | [ENTRY]                                                      |
| :-----: | :-------------------- | :-------------------- | :----------------------------------------------------------- |
|  [01]   | Any host              | `effect/ui`           | `Component.define`, `Feature.Service`, `Command.Service`     |
|  [02]   | Browser and server    | `effect/ui/html`      | `Html.component`, `BrowserHost`, `HtmlServer`, `HtmlHydrate` |
|  [03]   | Accessible controls   | `effect/ui/kit`       | `Dialog`, `Select`, `Menu`, and other parts builders         |
|  [04]   | Terminal              | `@effect/ui-opentui`  | `OpenTui.component`, `OpenTuiHost.run`                       |
|  [05]   | Message log inspector | `@effect/ui-devtools` | `DevTools.layer`, `DevToolsHeadless`, `DevToolsVite`         |
