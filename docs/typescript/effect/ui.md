# [EFFECT_UI]

Declarative MVU runtime, HTML host, SSR, hydration, DevTools, OpenTUI terminal host, and native target over `effect/ui` 4.2.1.

## [01]-[CORE_MODULES]

`effect/ui` exports 21 host-independent modules:

| [INDEX] | [MODULE]           | [ROLE]                                                                                             |
| :-----: | :----------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | `Component`        | MVU constructors (`define(...).make(...)`, `init`, `update`, `view`, `onPropsChange`, `shares`)    |
|  [02]   | `View`             | Element tree AST, keyed children, `View.Elements` host constraint                                  |
|  [03]   | `Command`          | Side-effect commands returned from `init` and `update`                                             |
|  [04]   | `Subscription`     | Scoped event streams bound to component lifecycle                                                  |
|  [05]   | `Mount`            | Scoped host-element lifecycle (`Mount.make`, `Mount.makeStream`)                                   |
|  [06]   | `Feature`          | Layer-swapped service-injected components (`Feature.Service`) rendered via `<Feature>.render(...)` |
|  [07]   | `Head`             | Host-neutral document head metadata (title, meta, links)                                           |
|  [08]   | `Renderer`         | Core diffing kernel and `Renderer.State` snapshot serialization                                    |
|  [09]   | `MessageLog`       | Wire-encoded update log (`WireHost`, `structural`) read by DevTools and tests                      |
|  [10]   | `Query`            | Effect-backed async queries with caching, invalidation, and stale tracking                         |
|  [11]   | `QueryPersistence` | Backing storage adapter for persisting `Query` caches                                              |
|  [12]   | `Route`            | Typed route patterns, codecs, and URL builders                                                     |
|  [13]   | `Router`           | Route table, `Router.Routes`, navigation commands, and active route state                          |
|  [14]   | `RouterStack`      | Stack-based navigation (`Entry`, `Stack`, `Navigation`, `layer`, `props`, `Screens`)               |
|  [15]   | `UiAtom`           | Bridge sharing `effect/reactivity` `Atom` values (`share`, `family`, `set`, `refresh`)             |
|  [16]   | `UiHttpApi`        | Typed `Query` and `Command` bindings over `effect/http-api` clients                                |
|  [17]   | `UiRpc`            | Typed `Query` and `Command` bindings over `effect/rpc` clients                                     |
|  [18]   | `UiSchema`         | Schema helpers for UI models and props codecs                                                      |
|  [19]   | `UiStruct`         | Structural equality and lens helpers for component models                                          |
|  [20]   | `Validation`       | Field and form validation rules, issues, and touched/dirty tracking                                |
|  [21]   | `Virtualizer`      | Host-neutral virtualized window math for lists and grids                                           |

`Component.define(...).make(...)` lifecycle rules:
- `onPropsChange(props, previous)` returns `Msg | undefined` whenever parent props change, skipping equal props
- Commands returned from `onPropsChange` defer until instance sync completes, and exceeding 100 chained prop updates throws
- `shares` and `reads` propagate typed values down component trees; `UiAtom.share` reads `AtomRegistry` from services without an ancestor provider
- `UiAtom` values do not SSR-dehydrate; pass server bootstrap state as root `props` (`includeProps: true`) into `Model` and `shares`

## [02]-[HTML_HOST]

`effect/ui/html` exports 16 barrel modules and 3 dedicated subpaths (`HtmlServerHttp`, `HtmlServerVite`, `MarkdownVite`):

| [INDEX] | [MODULE]           | [ROLE]                                                                         |
| :-----: | :----------------- | :----------------------------------------------------------------------------- |
|  [01]   | `Html`             | HTML and SVG element builders (`h.div`, `h.svg`), attributes, events, classes  |
|  [02]   | `BrowserHost`      | Client mount runtime and `HtmlRoot` root-component constraint                  |
|  [03]   | `BrowserRouter`    | History API router layer matching `Router.Routes`                              |
|  [04]   | `HtmlServer`       | `renderToHtml`, `document`, `serializeState`, `Static`, and `Nonce` references |
|  [05]   | `HtmlServerHttp`   | `layerHttp` adapter serving `HtmlServer` pages on `effect/http` routers        |
|  [06]   | `HtmlHydrate`      | `hydrate` and `decodeProps` attaching browser runtime to SSR markup            |
|  [07]   | `HtmlHead`         | Document `<head>` emitters (title, meta, links, `lang`)                        |
|  [08]   | `HtmlCommand`      | Ref-targeted DOM commands (`focus`, scroll, selection, clipboard)              |
|  [09]   | `HtmlSubscription` | Page subscriptions (`window`, `document`, media queries, animation frames)     |
|  [10]   | `HtmlMount`        | Element mounts (`onScreen` intersection observer, resize observer)             |
|  [11]   | `HtmlKeyboard`     | Keybindings, shortcut tables, and modifier normalization                       |
|  [12]   | `HtmlFiles`        | File input, drag-and-drop, and `File` reader commands                          |
|  [13]   | `HtmlImages`       | Image decoding, dimension probing, and preload commands                        |
|  [14]   | `HtmlScheduler`    | Browser animation-frame and microtask frame scheduler                          |
|  [15]   | `Canvas`           | 2D canvas element mount and draw loop                                          |
|  [16]   | `Markdown`         | AST-to-`Html` renderer for parsed Markdown documents                           |
|  [17]   | `MarkdownParser`   | CommonMark and GFM parser producing `Markdown` nodes                           |
|  [18]   | `MarkdownVite`     | `markdown(options)` Vite plugin compiling `.md` imports with frontmatter rules |
|  [19]   | `HtmlServerVite`   | Vite SSR plugin (`effect/ui/html/HtmlServerVite`) — banned in Rasm             |

SSR, hydration, and CSP3 rules in Rasm:
- Render with `HtmlServer` through `@rasm/web-hosting/html/renderer`, and hydrate via `@rasm/web-hosting/html/hydrate`
- Oxlint blocks `effect/ui/html/HtmlServerVite`; plugin build hooks delete `index.html` and collide with Cloudflare and Node builders
- Replace Vite `noncePlaceholder` on template shells before interpolating `rendered.html` or `rendered.state` to block nonce exfiltration
- `@rasm/http/policy/response` scopes style nonces to `style-src-elem`, keeping `style-src-attr 'unsafe-inline'` for positioning
- Keep `<html lang="...">` as single `lang` owner in shell templates; omit duplicate `HtmlHead.lang` calls
- `@rasm/color/theme/scheme` (`ColorScheme`) derives contrast-verified light/dark OKLCH palettes; `@rasm/color/theme/terminal` (`Terminal`) quantizes them to a terminal's depth and reported palette, and `@rasm/tui/theme` (`Theme`) applies it to OpenTUI

## [03]-[TESTING]

`effect/ui/testing` exports 8 host-independent test modules, and `effect/ui/html/testing` exports 11 DOM and SSR test modules:

| [INDEX] | [PACKAGE]                | [MODULES]                                                                                |
| :-----: | :----------------------- | :--------------------------------------------------------------------------------------- |
|  [01]   | `effect/ui/testing`      | `Case`, `Locator`, `Play`, `Scene`, `Steps`, `Story`, `TestHost`, `TestQuery`            |
|  [02]   | `effect/ui/html/testing` | `BrowserCase`, `HtmlLocator`, `HtmlPlay`, `HtmlScene`, `Ssr`, `TestHtmlHost`             |
|  [03]   | `effect/ui/html/testing` | `TestAnimationFrames`, `TestFiles`, `TestGlobalEvents`, `TestImages`, `TestMediaQueries` |

Test authoring contract:
- `Case.make` defines interactive fixtures shared by `/__workbench/` and headless Vitest runs
- `Story` drives `Component` state transitions in memory with `.shared(Key, value)` overrides and zero DOM overhead
- `HtmlScene` and `HtmlPlay` run user interactions against `TestHtmlHost` or real Playwright browsers via `BrowserCase`
- `Ssr.ssr` renders server HTML, hydrates browser state, and asserts markup parity

## [04]-[DEVTOOLS]

`@effect/ui-devtools` exports browser modules (`DevTools`, `DevToolsHeadless`, `Inspector`) and Node modules under `@effect/ui-devtools/node` (`DevToolsServer`, `DevToolsVite`):

| [INDEX] | [ENTRY]                           | [TARGET]           | [CAPABILITIES]                                                      |
| :-----: | :-------------------------------- | :----------------- | :------------------------------------------------------------------ |
|  [01]   | `DevToolsVite.plugin(options)`    | Vite dev server    | HMR model preservation (`hot`), overlay, `webMcp`, `/__workbench/`  |
|  [02]   | `DevTools.layer(options)`         | Browser app        | In-page inspector overlay, `Position`, `Exclusion`, `WebMcpOptions` |
|  [03]   | `DevToolsHeadless.layerWebSocket` | Terminal, headless | Streams `MessageLog` over `Socket.WebSocketConstructor` (port 4774) |
|  [04]   | `DevToolsServer.layer(options)`   | Node host          | WebSocket collector, viewer UI, and MCP server (`defaultPort` 4774) |

DevTools configuration:
- `DevToolsVite.plugin({ dispatch: true, overlay: { webMcp: { dispatch: true } }, workbench })` enables overlay, WebMCP, and `/__workbench/`
- `DevToolsVite.plugin` runs only during Vite `serve`, never during production `vite build`
- `DevToolsHeadless.layer` uses global `WebSocket`; `DevToolsHeadless.layerWebSocket` accepts a custom `Socket.WebSocketConstructor`

## [05]-[OPENTUI_AND_NATIVE]

`@effect/ui-opentui` targets terminal apps over `@opentui/core`, and `@effect/ui-native` targets React Native Fabric without React:

| [INDEX] | [PACKAGE]                    | [MODULES]                                                                               |
| :-----: | :--------------------------- | :-------------------------------------------------------------------------------------- |
|  [01]   | `@effect/ui-opentui`         | `OpenTui`, `OpenTuiHost`, `OpenTuiCommand`, `OpenTuiKeyboard`, `OpenTuiSubscription`    |
|  [02]   | `@effect/ui-opentui/testing` | `OpenTuiPlay`, `OpenTuiTest`, `TestOpenTuiEvents`                                       |
|  [03]   | `@effect/ui-native`          | Root elements, `./kit`, `./node`, `./testing`, `./networking`, `./assets` (Fabric host) |

`@rasm/tui` builds Rasm terminal apps over `@effect/ui-opentui` and `@opentui/keymap`, one export per module:
- Widgets are `OpenTui.component`s reading `Theme.shared`, `KeyMap`, and `Overlay` from context, never as parameters
- `./host` (`TuiHost`): `run` gates on `effect/cli` `canPrompt`, owns the `CliRenderer`, and mounts `Overlay.Host` after the root
- `./host` composes `layer` (renderer, `KeyMap`, `Theme`, `Overlay`, `AtomRegistry`); apps compose telemetry and `DevToolsHeadless`
- `./theme` (`Theme`): `ColorScheme` roles from seeds and the reported background, painted through `Terminal` over their ground
- `./theme` spacing steps scale by cell aspect, and a cue the depth cannot color moves to border weight or inverse video
- `./keymap` (`KeyMap`): chords, platform `mod`, APG actions, a typing gate, and key scopes where the live scope alone dispatches
- `./overlay` (`Overlay`): `open` stacks a modal, popover, or notification at a center, edge, or anchor and awaits its result
- `./overlay` modals cover the screen, paint the scrim, guard keys outside them, and restore focus on close
- `./widgets/*`: `Dialog`, `CommandPalette`, `Toaster`, `Form`, `List`, `Progress`, `AppShell`, and `KeyHints`
- `./harness` (`TuiHarness`): `mount` runs the package's layers on OpenTUI's native test renderer with frame and span capture
- `./harness` `play` runs them FFI-free on `TestHost` with `OpenTuiPlay` cursors over the root and `Overlay.Host`
- `./harness` `press` takes `@opentui/keymap` key notation on both paths; `play` keys reach the test keymap first
