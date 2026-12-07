---
name: ui
description: Use when building Model-View-Update interfaces with effect/ui, HTML SSR and hydration, effect/ui/kit components and CSS, effect/reactivity atoms, OpenTUI terminal interfaces, or @effect/ui-devtools.
---

# [TYPESCRIPT_UI]

Model-View-Update components, HTML server rendering and hydration, accessible component kits, reactive atoms, terminal hosts, and DevTools in Effect UI.

Use `typescript:coding` for Effect and Schema patterns, `typescript:transport` for HTTP API and RPC contracts, `typescript:testing` for UI stories and scenes, and `typescript:debugging` for runtime DevTools triage.

[REFERENCES]:
- [01]-[MVU](references/mvu.md): `effect/ui` modules covering `Component`, `View`, `Command`, `Query`, and `Router`
- [02]-[HTML_SSR](references/html-ssr.md): `effect/ui/html` modules, SSR, hydration, strict CSP3 nonces, Vite limits
- [03]-[KIT_CSS](references/kit-css.md): `effect/ui/kit` components, behavior primitives, `data-*` hooks, `@layer` and `@scope`
- [04]-[REACTIVITY](references/reactivity.md): `effect/reactivity` modules and `UiAtom` SSR boundaries
- [05]-[OPENTUI_AND_DEVTOOLS](references/opentui-and-devtools.md): `@effect/ui-opentui` terminal apps and `@effect/ui-devtools` setup

## [01]-[STATE_SELECTION]

| [INDEX] | [STATE_KIND]                   | [MECHANISM]                          | [SSR_DEHYDRATION]                                      |
| :-----: | :----------------------------- | :----------------------------------- | :----------------------------------------------------- |
|  [01]   | Local component state          | Component `model` Schema             | Serialized automatically in `HtmlServer.renderToHtml`  |
|  [02]   | Subtree shared state           | Headless `shares` / `reads` / `send` | Serialized automatically via provider model, reports   |
|  [03]   | Async read cache and mutations | `Query`, `UiHttpApi`, `UiRpc`        | Settled entries serialized under `~query`              |
|  [04]   | Reactive cross-tree graph      | `effect/reactivity`, `UiAtom`        | Does not dehydrate; pass bootstrap data via root props |
|  [05]   | URL and navigation stack       | `Route`, `Router`, `RouterStack`     | Resolved via `Router.props` and `Router.static`        |

## [02]-[HOST_BOUNDARY]

| [INDEX] | [TARGET]                 | [VOCABULARY]          | [ENTRY]                                                      |
| :-----: | :----------------------- | :-------------------- | :----------------------------------------------------------- |
|  [01]   | Host-neutral component   | `effect/ui`           | `Component.define`, `Feature.Service`, `Command.Service`     |
|  [02]   | Browser and HTML SSR     | `effect/ui/html`      | `Html.component`, `BrowserHost`, `HtmlServer`, `HtmlHydrate` |
|  [03]   | Accessible web controls  | `effect/ui/kit`       | Parts-builder components styled via `data-*` and `@layer`    |
|  [04]   | Terminal interface       | `@effect/ui-opentui`  | `OpenTui.component`, `OpenTuiHost.run`                       |
|  [05]   | Live timeline, workbench | `@effect/ui-devtools` | `DevTools.layer`, `DevToolsHeadless`, `DevToolsVite`         |
