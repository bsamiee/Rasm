# [UI_HTML_AND_SSR]

Pages render on a server, hydrate in a browser, and reach browser features through values.

## [01]-[MODULES]

Barrel `effect/ui/html` holds every module except those only a build or an HTTP server loads:

| [INDEX] | [GROUP]         | [MODULES]                                                                                       |
| :-----: | :-------------- | :---------------------------------------------------------------------------------------------- |
|  [01]   | Browser core    | `Html`, `BrowserHost`, `BrowserRouter`, `HtmlHydrate`, `HtmlHead`, `HtmlScheduler`              |
|  [02]   | Browser effects | `HtmlCommand`, `HtmlSubscription`, `HtmlKeyboard`, `HtmlMount`, `HtmlFiles`, `HtmlImages`       |
|  [03]   | Content         | `Canvas`, `Markdown`, `MarkdownParser`                                                          |
|  [04]   | Server          | `HtmlServer`                                                                                    |
|  [05]   | Own subpath     | `effect/ui/html/HtmlServerHttp`, `effect/ui/html/HtmlServerVite`, `effect/ui/html/MarkdownVite` |
|  [06]   | Ambient types   | `effect/ui/html/MarkdownContent`, `effect/ui/html/HtmlServerViteDocument`                       |

## [02]-[SSR_HYDRATION_AND_HEAD]

Server renders wait for queries and layers until `budget` (500 ms) ends, then encode what the browser adopts. `deadline` keeps queries that miss the budget running and sends their results in the same response:
- `HtmlServerHttp.layerHttp` serves a routed app, with `404` and redirects from its routes, and takes `deadline`
- `HtmlServer.renderToHtml` serves a render that needs a service of its request (signed-in user), and `renderToStream` one with a `deadline`
- `HtmlServer.streamDocument(document, page.late)` puts late results before the closing `</body>`, and status and headers hold what the budget knew
- Layers of a streamed render come from `Layer.build` in the request's scope, as `Effect.provide` closes them before late queries end
- `HtmlServer.document` makes module scripts of a streamed page `async` after the state, as a deferred script waits for the last result
- Stream queries, results holding `Schema.Redacted`, and queries with arguments from a late result start in the browser
- Proxies that buffer responses hold a streamed page until its last result
- `HtmlHydrate.hydrate` adopts the markup with `Router.props`, or with props `includeProps: true` encoded and `decodeProps` reads
- Encoded state is public, so a secret stays in `Schema.Redacted` or behind the server
- `static: true` marks data of prerendered and cached pages stale, which refetches each entry once after hydration
- Commands, mounts, subscriptions, and queries with `server: false` start after hydration, so data a server renders comes from a `Query`
- `HtmlHead` owns title, metadata, and the attributes of `<html>` and `<body>`, which a template leaves out
- `compilerOptions.types` lists `MarkdownContent` for Markdown imports and `HtmlServerViteDocument` for the virtual document
- Bundles take the `production` import condition, which drops development checks and hot reload

## [03]-[CSP3_NONCES_AND_VITE_CAVEATS]

`HtmlServer.Nonce` gives one response its nonce, and the middleware that creates it sends the policy:

```ts
import { Effect, Layer, Schema } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpRouter, HttpServerResponse } from 'effect/http';
import { Route } from 'effect/ui';
import { Html, HtmlServer } from 'effect/ui/html';
import { layerHttp } from 'effect/ui/html/HtmlServerHttp';

const AppRoute = Route.union({ Home: Route.make('/'), NotFound: Route.make('/*') });

const App = Html.component({
    name: 'App',
    props: Schema.Struct({ route: AppRoute }),
    model: Schema.Null,
    message: Schema.Never,
}).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => AppRoute.match(h.props.route, { Home: () => h.h1('Home'), NotFound: () => h.h1('Page not found') }),
});

const Nonced = HttpRouter.middleware(
    Effect.map(
        SecureRandom.SecureRandom,
        (random) => (respond) =>
            Effect.flatMap(random.uuidV4(), (nonce) =>
                Effect.map(
                    Effect.provideService(respond, HtmlServer.Nonce, nonce),
                    HttpServerResponse.setHeader(
                        'content-security-policy',
                        `script-src 'nonce-${nonce}' 'strict-dynamic'; style-src-elem 'self' 'nonce-${nonce}'; object-src 'none'; base-uri 'none'`,
                    ),
                ),
            ),
    ),
);

const pages = (template: string) =>
    layerHttp(App, {
        routes: AppRoute,
        document: (page) => HtmlServer.document(template, page, { noncePlaceholder: '__NONCE__' }),
    }).pipe(Layer.provide(Layer.provide(Nonced.layer, SecureRandom.layerWebCrypto)));
```

- `HtmlServer.document` replaces the placeholder in the template alone, so rendered content never receives a nonce
- Cached and prerendered pages outlive a nonce, so their policy lists script hashes
- Policies with `default-src` or `style-src` add `style-src-attr 'unsafe-inline'`, as server markup holds `style` attributes
- `HtmlServerVite.plugin({ entry, serverOutDir })` writes a server entry exporting `handler` and `dispose` for any Fetch host
- Vite evaluates that entry in Node during a build, so an entry importing Workers modules renders through `HtmlServer` itself
- Component libraries built on `effect/ui` join a linked `effect` in `ssr.noExternal`, as views of another copy fail to render

## [04]-[BROWSER_EFFECTS_AND_MEDIA]

Browser features are commands, subscriptions, or mounts, so a test replaces each without a DOM:

| [INDEX] | [FEATURE]                            | [MEMBERS]                                                                         |
| :-----: | :----------------------------------- | :-------------------------------------------------------------------------------- |
|  [01]   | Focus, scroll, selection, and paint  | `HtmlCommand`                                                                     |
|  [02]   | Document, window, and media listener | `HtmlSubscription`                                                                |
|  [03]   | Shortcuts and key sequences          | `HtmlSubscription.shortcuts`, `HtmlSubscription.keySequences`, `HtmlKeyboard`     |
|  [04]   | Element visibility                   | `HtmlMount.OnScreen`                                                              |
|  [05]   | File choice, content, and download   | `HtmlFiles.pick`, `HtmlFiles.readAsBytes`, `HtmlFiles.download`                   |
|  [06]   | Image decoding                       | `HtmlImages`                                                                      |
|  [07]   | Drawing from shapes                  | `Canvas.view`                                                                     |
|  [08]   | Markdown as views                    | `MarkdownParser.parseMarkdown`, `Markdown.view`, and `MarkdownVite` at build time |
