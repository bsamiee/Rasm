# [PORTFOLIO]

Portfolio publishes architectural projects and studies as one server-rendered `effect/ui` page with an owner-only editor.

## [01]-[OWNERSHIP]

[ORDER]: Each feature takes the first available form: web platform API, owning `effect/ui` or `@rasm/*` member, then app code:
- `Intl` formats numbers and lists, CSS counters number list items, and Navigation API holds page location
- Components build on `effect/ui`, `effect/ui/html`, `effect/ui/kit`, `@rasm/web-ui`, and `@rasm/web-media` in pure `.ts` modules
- Editor, viewers, upload inspection, and PDF code load as lazy chunks at first need
- `site/site.cases.ts` registers `Case.make` scenes served at `/__workbench/` via `DevToolsVite.plugin` and verified via `effect/ui/testing`

## [02]-[MODEL]

[SCHEMA]: Effect `Schema` under `model/` defines every value Worker, page, and editor exchange:
- Media kinds are `Schema.Class` members of `Asset` tagged by `kind`, accepted media types derive from member `mime` literals
- `Asset.Stored` is the stored and upload form, and `Api.locate` adds `href` URLs from `Api` on document reads and finished uploads
- ALWAYS derive options and upload restrictions from schema `.literals` and `.members`, and fold assets through `Asset.match` and `Asset.guards`
- `Asset.Id` and `id` fields of `Entry` and `Composition` brand every id, so swapped ids fail to compile
- Document fields added in later builds take `Schema.withDecodingDefaultKey`, keeping stored documents decodable
- Text fields are optional keys through `Prose`, trimming on decode/encode and dropping blank text so absent text stays unset
- Stored forms are `Schema.toEncoded` of resolved schemas, with no second declaration
- `Placement` resolves stored asset ids through `Schema.decodeTo` and `SchemaGetter.transformEffect` against the `Asset.Library` service
- Dangling or mistyped asset references fail decoding with `SchemaIssue.InvalidValue` and an owner-readable message
- Placement union cases hold only fields their renderer reads
- Collection invariants are `Schema.makeFilter` checks on their owning struct, reporting each issue at its path
- Publication-only rules are a `Schema.check` on publish payloads, skipped by draft payloads
- Schema checks run on encode so invalid editor requests fail before leaving the browser

[CONTRACT]: `HttpApiBuilder` serves and `HttpApiClient.make(Api)` inside `Command.make` calls one `Api` over `StoredPortfolio`, and editor mutations encode resolved `Portfolio`:
- Expected failures are `HttpApiError` variants and `Api` member `Schema.TaggedError` classes with `httpApiStatus`, matched on `_tag`
- `CurrentUser.RequireAllowed` (`@rasm/web-hosting/auth/current-user`) is an `HttpApiMiddleware.Service` accepting allowed sessions on every endpoint except asset `read`
- `Identity.provide` composes over `access` in `server/main.ts` and refuses cross-origin unsafe requests via `OriginPolicy` `crossOrigin`
- Asset `read` types its path and failures in `Api` and answers with a ranged `HttpServerResponse` from `ObjectStorage.serve`
- Rendered page is the only `HttpRouter` route
- Asset `begin` records an attempt and keys, `sign` presigns open keys, and `complete` verifies objects and publishes

## [03]-[WORKER]

[HANDLERS]: Worker is one Effect `Layer` graph built once per isolate through `serve` of `@rasm/web-hosting/server` under `workerd`:
- Operations are `Effect.fn` spans, and `Effect.catchTag` turns SQL, schema, and platform failures into a logged `ServiceUnavailable`
- `SqlClient` stores complete encoded documents and assets as JSON while object storage holds media bytes
- Store reads decode joined JSON documents and asset collections through `PortfolioData` at store boundaries
- ALWAYS enforce storage invariants as conditions of writing SQL statements
- Placement references derive through one query over stored documents and incoming drafts
- Draft and published documents each store one JSON body and a revision encoded as a strong ETag through `Revision`
- Stale `If-Match` answers with stored revision, succeeding when stored draft matches submitted body, else failing with `PreconditionFailed`
- Draft saves, publishes, and stored revision reads share one `atomic` batch, as do each release sweep and its object list
- Drafts placing missing, mistyped, or out-of-range files fail with `PlacementConflict` naming each placement path
- `ObjectStorage.serve` evaluates preconditions and ranges for media reads inline under the asset name, and `ResponsePolicy` adds `nosniff`
- Browsers upload media bytes straight to the bucket via `ObjectStorage.sign`, enforcing content type, size, and `If-None-Match`
- Uploads are idempotent per asset id; matching metadata repeats succeed while differing metadata conflicts
- Asset JSON records upload attempts and object keys so interrupted uploads and removals remain available for owner cleanup
- Asset reads serve published assets to visitors with one-day browser caching, and serve other assets to owners alone (`NotFound` to visitors)

## [04]-[PAGE]

[RENDER]: Worker and Node entries render `Site` via `Renderer.render` (`@rasm/web-hosting/html/renderer`) with `includeProps: true`, and browsers hydrate via `hydrate` (`@rasm/web-hosting/html/hydrate`):
- `index.html` owns `<html lang="en">` and `<div id="app"><!--app-html--></div>`; `Site` omits `HtmlHead.lang('en')`
- Served markup holds published document and session alone; `SiteState.Bootstrap` passes as root `Site` `props` (`HtmlHydrate.decodeProps`)
- Root page state lives in `Site` `Model` and `shares` because `UiAtom` does not dehydrate during SSR
- `Site` renders `<title>` and description `<meta>` through `HtmlHead`, leaving `index.html` free of duplicate document metadata
- `site/navigation.ts` tracks fragment, selection, and scroll over Navigation API, intercepting page writes so writes avoid scrolling or focus jumps
- Fragments name active project and selected composition; selection pushes history and scrolling replaces it
- In-page project links and the phone select move focus to the chapter heading; typed fragments and traversals restore selection and scroll position
- At page end where the tracking line cannot reach last sections, scrolling keeps current fragment while its section stays in view
- `Work index` is one navigation holding the side index and the phone select, and `site/theme.css` shows one per viewport width
- `site/chapter.ts` draws compositions in `@rasm/web-ui` `Carousel` (native scroll snap settling on `scrollend`), its previous and next parts on `kit.Toolbar` and `kit.Button`
- `site/overview.ts` lays the contact sheet out as a `listbox` grid, arrow keys moving by tile geometry through `SpatialNavigation`

[STYLE]: `site/main.ts` imports `virtual:@rasm/web-ui/theme.css`, which the web-ui theme plugin serves from `theme.config.ts`, and `site/theme.css` imports `@rasm/web-ui/styles/{reset,base,form,collection,interaction,display,navigation,overlay}.css` (supplying `reset`) and declares layer order `tokens, base, vendor, components, editor`; lazy chunks import `editor/editor.css` and `media/pdf-sheet.css`:
- Kebab-case classes and `effect/ui/kit` `data-*` state attributes style controls; third-party CSS enters via `@import ... layer(vendor)`
- `virtual:@rasm/web-ui/theme.css` sets `color-scheme: light dark` and `oklch()` `light-dark()` tokens, and `siteAssets` reads the same `ColorScheme` for favicons and `theme-color`
- Styles use features Chrome, Safari, and Firefox support; partial features sit in `@supports` where pages read cleanly without them
- Figures pass continuous values (ratio, focus) as registered `style` properties and closed sets (alignment, scale, framing) as `data-*`
- Editor control rules sit inside `@scope (.editor) to (.media-figure)`, keeping site controls and hosted figures isolated
- `effect/ui/kit` owns controls, focus, selection, and popovers; `$.viewTransition()` owns media expansion transitions with reduced-motion fallbacks
- ALWAYS give each interaction a keyboard path, accessible name or live announcement, focus target, and reduced-motion form

## [05]-[MEDIA]

[FIGURES]: `MediaFigure` renders placements from resolved assets, selecting loading, chrome, and expansion by presentation:
- `Match.discriminatorsExhaustive` over placement `kind` selects each renderer
- Labels derive in `media/labels.ts`, source sets via `Rendition.srcset` (`@rasm/web-media/asset/rendition`), and asset URLs from each asset's `href`
- Presentation, priority, and the `active` prop decide media loading, fetch priority, and video playback
- Image renditions fill `srcSet` while expanded views load the original; renditions share source authorization, publication, and removal
- Load failures render an original file link and retry action when a repeat can succeed
- `media/media-figure.ts` pairs `@rasm/web-ui` `overlay/dialog` with `$.viewTransition()`, keeping `view-transition-name: active-media` unique
- Expanded views display the cached thumbnail while `Viewport` or `Reader` upgrades
- `@rasm/web-ui/interaction/viewport` (`Viewport`) owns image pan and zoom: its `frame` part takes `@use-gesture/vanilla` gestures and keys, its `surface` part the transform, and `Panzoom` passes step, wheel rate, and bounds
- `@rasm/pdf/viewer/reader` (`Reader`) opens each sheet's document over `Pdf.mount`, previewing through range requests (`disableStream`, `disableAutoFetch`)
- Sheets render `Reader` in `Preview` mode and, expanded, in `Full` mode with web-ui `Viewport.gestures` (pinch and Ctrl+wheel zoom, pan drags), find, page labels, annotation tools, and download, leaving arrow keys to the PDF.js scroller
- Sheet previews draw annotations without a text layer; videos carry no text track because owners burn captions in and write transcripts

## [06]-[EDITOR]

[STATE]: Editor components use `effect/ui/kit` (`Tabs`, `Toolbar`, `Form`, `Field`, `Input`, `Slider`, `Checkbox`, `CheckboxGroup`, `FileDrop`, `Progress`) and `@rasm/web-ui` (`display/icon`, `form/field`, `form/choice`, `form/error-summary`, `overlay/dialog`, `overlay/host`, `collection/action-menu`, `collection/reorderable`):
- Editor async operations in `editor/state.ts` run `HttpApiClient.make(Api)` inside `Command.make`, returning `Schema.TaggedUnion` outcomes
- Draft edits are `Optic` modifications returning a new portfolio; identity against last saved or loaded snapshot marks unsaved work
- Unions holding a draft portfolio build through `UiSchema.TaggedEnum` constructors, as schema `make` copies nested values
- Save failures keep edits; `ErrorSummary` lists the issues and focuses each field through `Field.Focus`
- Draft and recovery loads each hold one `Remote` case (`Loading`, `Loaded`, `Failed`), and `busy` names the one running save, reload, or delete
- `workspace` holds the entries panel as one `Workspace` case (list, entry with composition, or placement with file) and `tab` holds the active panel
- Discard and upload mutations return `Schema.TaggedUnion` outcomes so the editor refreshes recovery state directly after completion
- Precondition failures keep local edits and offer reload or overwrite of stored revision, each confirmed through `Overlay.Confirm`
- Pending uploads block publish and reload
- ALWAYS map typed failures to owner copy stating what stayed kept and the next step
- ALWAYS state consequences code cannot enforce (whole PDF public, captions burned in, keep tab open during uploads)

[UPLOADS]: `uploadObject` (`@rasm/object-storage/upload`) owns direct uploads to presigned bucket URLs over Effect `HttpClient` and `effect/encoding` `Xml`, streaming `ByteSize` progress beside the multipart upload id:
- Preprocessing probes media in a worker via `IngestWorker` (`@rasm/web-media/ingest/worker`), PDF sheets via `Pdf.pages`, decoding an `Asset` first
- `MetadataEngine` (`@rasm/web-media/ingest/metadata`) strips originals of location and serials, and PDFs and types ExifTool cannot write upload as is
- Files up to one `Presigned.multipart` part run `PutObject`, larger ones multipart uploads aborting on failure unless `abortOnError` is false
- `HttpClient.retryTransient` retries each request through transient failures and `Retry-After` delays
- `resume` continues a multipart upload by its id from the parts `ListParts` returns, uploading the parts it lacks
- Upload items hold the picked `File` and one `UploadStatus` case (`Queued`, `Reading`, `Uploading`, `Saving`, `Done`, `Failed`)
- Preprocessing failures name their remedy: unlocked export for protected PDFs, new export for refused files, or retry for failed loads
- File destinations stay editable until processing starts; PDF sheets are chosen after upload, and successes insert compositions in queue order
- Upload recovery lists incomplete uploads and removals, each with a discard action confirmed through `Overlay.Confirm`

## [07]-[HOSTING]

[DECLARATION]: `hosting.config.ts` declares the app once as a `WebApp`, read by every runtime, projection, and deployment:
- `DB` is a `Sqlite` store and `BUCKET` is a `Bucket` with lifecycle rules and direct-upload CORS rules
- `access.allowedEmails` holds accepted sign-in addresses; deployment targets and container limits live in `@rasm/infra`
- `cloudflare.config.ts` projects `WebApp` via `cloudflareConfig` (`compatibilityDate: '2026-11-27'`) with assets binding and `APP_ENVIRONMENT`
- `AWS_*` text bindings sign against miniflare route `CorePaths.R2_S3`, replaced on deploy with an issued R2 token
- Worker and Node load one `server/main.ts` importing `hosting.config.ts`; `tsconfig.json` references app, node, and worker programs
- `nx install @rasm/portfolio` applies `portfolio-preview.local.rasm.localhost`; `deploy--pulumi` deploys previews or `-c release` production
- `dry-run--pulumi` previews over Build Output on disk; `--operation=destroy` empties preview buckets and deletes Cloudflare resources
- Stack `<app>.cloudflare` creates D1 databases, R2 buckets with lifecycle rules, and Cloudflare Access on sign-in

[SERVERS]: `server/main.ts` passes `WebApp` and routes to `serve` of `@rasm/web-hosting/server` (`workerd` serves Worker, default serves Node):
- Routes receive `DB` (D1 or Node `node:sqlite`) and `BUCKET` (R2 or S3) by binding name
- `ObjectStorage.sign` presigns with `AWS_*` variables, resolving endpoints against served requests and `S3_PUBLIC_ENDPOINT_URL`
- Workers emit JSON logs and export spans at invocation end; Node uses `NodeTelemetry.layerFromConfig` (`<NAME>_LOG_{LEVEL,FILTER,TARGET,...}`)
- `vite.config.ts` wires `DevToolsVite.plugin` with `dispatch`, `overlay.webMcp.dispatch`, and `workbench` (`cases: '/site/**/*.cases.ts'`)
- `siteAssets` (`@rasm/web-hosting/vite/site-assets`) reads `icons/mark.svg` and `site/theme.css` to emit ICO, touch icon, SVG, and theme meta
- `server/documents.ts` serves production CSP merging storage origin into `connect-src` for allowed sessions via `ResponsePolicy.mergeContentSecurity`
- `Renderer.render` sets `script-src` nonces; `style-src-elem` nonces apply only when `styleNonce: true` (`documents.ts` uses `'unsafe-inline'`)
- Suites verify SSR (`assertValidHtml`) and WCAG 2.2 AA accessibility (`Accessibility`)
- UI suites use `TestHost` and `Locator` (`effect/ui/testing`) with `HtmlPlay`, `HtmlLocator`, and `BrowserCase` (`effect/ui/html/testing`)

[IDENTITY]: Handlers read signed-in users via `Identity` (`@rasm/web-hosting/auth/identity`), and views read the visitor-safe `Session` (`@rasm/web-hosting/auth/session`):
- `ACCESS` holds JSON config for `ForwardAuth` headers or `CloudflareAccess` (`CF_Authorization` cookie or header)
- `vite dev` without `ACCESS` serves an `HtmlServer` dev sign-in page; production refuses startup without `ACCESS` when `allowedEmails` is set
- Pages stay public, access guards `Session.paths.signIn`, and owner endpoints refuse every other session
- `Identity.session` returns `signedOut`, `signedIn`, or `allowed` when verified email matches `access.allowedEmails` (`ALLOWED` overrides locally)

[STORAGE]: `server/catalog.ts` declares `documents` and `assets` tables as `Table` values:
- Queries sit beside handlers in `server/<aggregate>.ts`; `Catalog.layer` reconciles snake-case tables once at startup
- Multi-word columns reference `sql('objectKey')` or `Table` statics; queries name every column and new required columns carry defaults
- Asset availability is VIRTUAL column `available` over `objectKey` and `removing`
