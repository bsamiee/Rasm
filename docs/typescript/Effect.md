# [EFFECT]

Rasm conventions over `effect`, `ReasonError`, `@rasm/web-hosting`, `@rasm/web-ui`, `@rasm/tui`, and `@rasm/chat`.

## [01]-[RUNTIME_AND_ERRORS]

Workspace Effect configuration, patches, and `ReasonError` conventions:
- `tsconfig.base.json` sets `@effect/language-service` `diagnostics: false`, `inlays: true`, `allowedUnstableApis`, `allowedExperimentalApis`
- `tsconfig.base.json` sets `barrelImportPackages: ["effect"]`, `brandedSchemaClasses`, and `keyPatterns` for `@effect/tsgo`
- `.config/patches/` Effect patch keeps `Array.groupWith` and `chunksOf` single-pass and `makeNdjson` single-scan, and blocks `effect/chat/internal/*`
- `.config/patches/` Effect patch declares `fetchpriority` on `HtmlHead.LinkAttributes` for head link rendering
- Oxlint blocks `effect/chat/internal/*` (`Chat.withoutRetries`), `HtmlServerVite`, `@effect/platform-*` barrels, and superseded packages
- `effect/encoding` `Zip` handles ZIP across hosts, `Yaml.parseAll` handles multi-document streams, `jsonc-parser`/`toml-patch` preserve layout

`@rasm/errors/reason` (`libs/typescript/data/errors/reason.ts`) standardizes tagged reason errors across domain libraries:
- Domain errors extend `Schema.TaggedError<Self, { readonly brand: unique symbol }>()` directly with `ReasonError.fields({ ... })`
- Direct heritage keeps `@effect/tsgo` schema checks active without base-class factory wrappers
- Error classes expose `of` and `from` via `ReasonError.input`, keep `message` as own field, and define `[ErrorReporter.*]` as prototype getters
- Error modules omit HTTP server types; RFC 9457 responses live at HTTP server boundaries via `@rasm/http/message/problem`

## [02]-[WEB_UI_AND_HOSTING]

`@rasm/web-hosting` integrates `effect/http`, `effect/http-api`, and `effect/ui/html` across Node and Cloudflare Workers:
- `./server` exports conditional `./server/worker.ts` (`workerd`) and `./server/node.ts` (`default`), mounting via `Mount.make`
- `Renderer.render` serves `HtmlServer.renderToHtml` and `HtmlServer.document` through `Renderer.fromFileSystem` or `fromFetcher`
- `Renderer.render` replaces Vite `noncePlaceholder` before interpolating HTML or state, avoiding nonce exfiltration
- `@rasm/http/policy/response` scopes style nonces to `style-src-elem` while keeping `style-src-attr 'unsafe-inline'` for positioning
- Shell templates keep one `<html lang="...">` owner and omit duplicate `HtmlHead.lang` calls
- `Mount.make` decodes bindings, maps `HostingError` to Problem responses, and offers `Mount.untraced` for probes and metrics routes
- `UiAtom` values do not SSR-dehydrate via `HtmlServer.serializeState`; pass server bootstrap data via root `props` (`includeProps: true`)

`@rasm/web-ui` builds accessible web interfaces over `effect/ui/kit`:
- `Theme.toCss` emits `@layer reset, tokens, base, vendor, components, motion, app;`, importing third-party CSS into `vendor`
- `Theme` runs in Vite config (`virtual:@rasm/web-ui/theme.css`, `postcss-custom-media`, `light-dark()`); components read cascade tokens
- `Overlay.open`, `Confirm`, `Prompt`, and `Choose` await an `Option` over manual popovers with `inert` and `Overlay.page` shadow roots
- View-owned `Dialog`, `Popover`, and `Tooltip` take `open`; `Reorderable` provides non-drag `move` parts; `.react-aria-*` stays banned

## [03]-[TUI_AND_CHAT]

`@rasm/tui` builds terminal apps over `@effect/ui-opentui` and `@opentui/keymap`:
- Widgets are `OpenTui.component` definitions reading `Theme.shared`, `KeyMap`, and `Overlay` from context, never as parameters
- `TuiHost.run` gates on `effect/cli` `canPrompt`, owns `CliRenderer`, mounts `Overlay.Host` after root, and provides runtime layers
- `Theme` quantizes `ColorScheme` via `Terminal`, scales spacing by cell aspect, and shifts collapsed cues to border weight or inverse video
- `KeyMap` dispatches chords, `mod`, typing gates, and scopes; `Overlay.open` stacks layers, traps modal keys, and restores focus on close
- `TuiHarness` offers `mount` on OpenTUI's native test renderer (`frame`, `spans`) and FFI-free `play` over `TestHost` + `OpenTuiPlay` (`press`)

`@rasm/chat` provides operational ingress, dispatch, and platform adapters over `effect/chat`:
- `Ingress` records span attributes and `OperationMetrics`, converting non-interrupt failures into logged `ChatHandler.NotAccepted`
- `ThreadRunner` serializes per-thread turns via `Semaphore(1)`, cancellation `Latch`, and `Effect.scopedWith` around `RcMap.get`
- `TenantRouter` manages per-tenant `LayerMap` instances; `Agent` provides `hydratePrompt`, `streamReply`, `degradeContent`, and `Approval`
- `ChatDispatchError` formats `ChatThread` values via `ReasonError.input`; `loadConfig` reads `<platform>.<key>` via `ConfigProvider.constantCase`
- Platform layers pin egress (`Teams` `TeamsChat.Cloud`, `Telegram` `defaultApiUrl`/`apiUrl` + `MigrationStore`, `Discord`, `Slack`, `WhatsApp`)
