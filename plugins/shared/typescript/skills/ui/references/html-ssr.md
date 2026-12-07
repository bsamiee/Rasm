# [UI_HTML_AND_SSR]

`effect/ui/html` modules covering browser mounting, server rendering, hydration, strict CSP3 nonces, Vite limits, files, media, and Markdown.

## [01]-[MODULES]

| [INDEX] | [GROUP]          | [MODULES]                                                                                       |
| :-----: | :--------------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | Browser core     | `Html`, `BrowserHost`, `BrowserRouter`, `HtmlHydrate`, `HtmlHead`, `HtmlScheduler`              |
|  [02]   | Browser effects  | `HtmlCommand`, `HtmlSubscription`, `HtmlKeyboard`, `HtmlMount`, `HtmlFiles`, `HtmlImages`       |
|  [03]   | Rendering extras | `Canvas`, `Markdown`, `MarkdownParser`                                                          |
|  [04]   | Server barrel    | `HtmlServer` (`renderToHtml`, `document`, `serializeState`, `Static`, `Nonce`)                  |
|  [05]   | Subpath runtime  | `effect/ui/html/HtmlServerHttp`, `effect/ui/html/HtmlServerVite`, `effect/ui/html/MarkdownVite` |
|  [06]   | Ambient types    | `effect/ui/html/MarkdownContent`, `effect/ui/html/HtmlServerViteDocument`                       |

## [02]-[SSR_HYDRATION_AND_HEAD]

- Render trees on the server via `HtmlServer.renderToHtml(App, props, { budget, key, static, includeProps, nonce })`
- Server renders never execute commands and run only query-watch subscriptions within `budget` (default `500 ms`)
- Mount routed SSR apps in `HttpRouter` via `HtmlServerHttp.layerHttp` to resolve routes, emit 404s and redirects, and pass `Router.props`
- Set `HtmlServer.Static` (`true`) or `static: true` on CDN/prerendered HTML to mark hydrated queries stale unless `staleTime` is `'Infinity'`
- Hydrate via `HtmlHydrate.hydrate` or `hydrateEffect`; decode root props via `HtmlHydrate.decodeProps` when `includeProps: true` is set
- Keep `HtmlHead` (`lang`, `dir`, `meta`, `link`, `style`, `jsonLd`, `htmlClass`, `bodyClass`, `htmlData`, `bodyData`) as sole `<html lang>` owner
- Omit `lang` from the static HTML template when `HtmlHead.lang` sets it; otherwise `HtmlServer.document` emits duplicate attributes
- Add `effect/ui/html/MarkdownContent` and `HtmlServerViteDocument` to `compilerOptions.types` when importing Markdown or Vite document modules
- Enable the `production` export condition in production builds to resolve `#ui/dev` and `#ui/hot` to their disabled stubs

## [03]-[CSP3_NONCES_AND_VITE_CAVEATS]

- Provide a fresh cryptographic nonce per request via `HtmlServer.Nonce` (or `options.nonce`) and pass `{ noncePlaceholder }` to `HtmlServer.document`
- `HtmlServer.Nonce` stamps head `<style>`, state `<script>`, and `noncePlaceholder`; HTTP middleware must send the `Content-Security-Policy` header
- `HtmlServer.document` substitutes `noncePlaceholder` in the template before inserting rendered HTML and state, blocking user-content nonce forgery
- Pass `nonce: ''` to suppress nonce injection when a response intentionally disables nonce headers
- Omit `'unsafe-inline'` in `script-src`; bind the nonce to `script-src` and `style-src-elem`, keeping `style-src-attr 'unsafe-inline'` for layout
- Skip `HtmlServerVite.plugin` on Cloudflare Workers and custom Node servers: its build hook deletes `index.html` and collides with host SSR pipelines
- Render directly with `HtmlServer.renderToHtml` and `HtmlServer.document` on custom server entries

```ts
import { Effect } from 'effect';
import { HtmlServer } from 'effect/ui/html';

const renderPage = <Model, R>(
    template: string,
    nonce: string,
    render: Effect.Effect<HtmlServer.Rendered<Model>, never, R>,
) =>
    render.pipe(
        Effect.provideService(HtmlServer.Nonce, nonce),
        Effect.map((rendered) =>
            HtmlServer.document(template, rendered, {
                noncePlaceholder: '__CSP_NONCE__',
            }),
        ),
    );

export { renderPage };
```

## [04]-[BROWSER_EFFECTS_AND_MEDIA]

- Track viewport visibility with `HtmlMount.onScreen` / `HtmlMount.OnScreen` (`IntersectionObserver`) without storing DOM nodes in models
- Read, pick, and download user files via `HtmlFiles` (`readAsBytes`, `readAsText`, `readAsDataUrl`, `Pick`, `pick`, `download`) and `HtmlImages`
- Bind shortcuts via `HtmlKeyboard`, global DOM listeners via `HtmlSubscription`, focus/clipboard/history via `HtmlCommand`, drawing via `Canvas`
- Parse and render Markdown views with `Markdown`, `MarkdownParser`, and Vite builds via `MarkdownVite`
