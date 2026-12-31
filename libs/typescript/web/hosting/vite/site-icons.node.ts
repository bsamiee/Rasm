import { dirname, posix, resolve } from 'node:path';
import type { AdaptiveColor } from '@rasm/color/theme/adaptive';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { CacheControl } from '@rasm/http/message/cache-control';
import { Array, Cause, Duration, Effect, Exit, Function, Layer, Option, Record, Schema, String, Struct } from 'effect';
import { Mime } from 'effect/http';
import { normalizePath, type Plugin, type ResolvedConfig, type ViteDevServer } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';
import { HostingError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const BODIES: Record.ReadonlyRecord<string, (bytes: Uint8Array) => Uint8Array | undefined> = { GET: Function.identity, HEAD: Function.constUndefined };

const cacheControl = CacheControl.make({ 'no-cache': true }).header;

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeManifest = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));

// --- [COMPOSITION] ---------------------------------------------------------------------

const services = Layer.unwrap(Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: HostingError.from({ _tag: 'Unavailable' }, '@effect/platform-node/NodeServices') }).pipe(Effect.map(({ layer }) => layer)));

const siteIcons = ({ fill, background, icon, manifest }: { readonly fill: AdaptiveColor; readonly background: AdaptiveColor; readonly icon: `${string}.svg`; readonly manifest?: Omit<WebAppManifest, 'icons'> & { readonly name: string } }): Plugin => {
    const hex = { light: background.light.toHex(), dark: background.dark.toHex() };
    const state: { config?: ResolvedConfig; watchedFiles: ReadonlySet<string>; watcher?: ViteDevServer['watcher'] } = { watchedFiles: new Set() };
    const isDrawing = (root: string, file: string, event: 'create' | 'update' | 'delete') => state.watchedFiles.has(file) || (event === 'create' && posix.dirname(file) === normalizePath(resolve(root, dirname(icon))) && posix.extname(file) === '.svg');
    const [render, invalidate] = Effect.runSync(
        Effect.gen(function* () {
            const config = yield* Effect.fromNullishOr(state.config);
            const invalid = HostingError.from({ _tag: 'Invalid' }, icon);
            const { base } = config;
            const [{ IconFamily }, { Resvg }, { IconTheme }, { webIcons }] = yield* Effect.tryPromise({
                try: () => Promise.all([import('@rasm/iconography/family'), import('@rasm/iconography/rendering/resvg.node'), import('@rasm/iconography/rendering/theme'), import('@rasm/iconography/web')]),
                catch: HostingError.from({ _tag: 'Unavailable' }, icon),
            });
            const family = yield* Effect.mapError(IconFamily.load(resolve(config.root, icon)), invalid);
            const web = yield* webIcons(family, { theme: IconTheme.of(fill), background: background.light, base }).pipe(Effect.provide(Resvg.layer()), Effect.mapError(invalid));
            const manifestAssets = yield* Effect.forEach(
                Array.fromNullishOr(manifest),
                Effect.fnUntraced(function* (webManifest) {
                    const name = 'manifest.webmanifest';
                    const json = yield* encodeManifest({ short_name: webManifest.name, display: 'standalone', start_url: base, theme_color: hex.light, background_color: hex.light, ...webManifest, icons: web.manifestIcons });
                    return { name, bytes: new TextEncoder().encode(json), type: yield* Effect.fromOption(Mime.getType(name)) };
                }),
            ).pipe(Effect.orDie);
            const links = [...web.links, ...manifestAssets.map(({ name }) => ({ rel: 'manifest', href: `${base}${name}` }))];
            const referencedUrls = new Set([...links.map(Struct.get('href')), ...manifestAssets.flatMap(() => web.manifestIcons.map(Struct.get('src')))]);
            const metas =
                hex.light === hex.dark
                    ? [
                          { name: 'theme-color', content: hex.light },
                          { name: 'color-scheme', content: `only ${ColorScheme.mode(background.light)}` },
                      ]
                    : [...Record.collect(hex, (mode, content) => ({ name: 'theme-color', content, media: `(prefers-color-scheme: ${mode})` })), { name: 'color-scheme', content: Record.keys(hex).join(' ') }];
            const sources = Array.getSomes(Array.map(family.masters, ({ sourcePath }) => sourcePath)).map(normalizePath);
            state.watchedFiles = state.watchedFiles.union(new Set(sources));
            state.watcher?.add(sources);
            return {
                assets: Record.filter(
                    Record.fromIterableWith([...Record.collect(web.files, (name, file) => ({ name, ...file })), ...manifestAssets], (entry) => [`${base}${entry.name}`, entry]),
                    (_, url) => referencedUrls.has(url),
                ),
                tags: Record.collect({ link: links, meta: metas }, (tag, attributes) => attributes.map((attrs) => ({ tag, attrs, injectTo: 'head' as const }))).flat(),
            };
        }).pipe(
            Effect.provide(services),
            Effect.cachedInvalidateWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        ),
    );
    return {
        name: '@rasm/web-hosting/vite/site-icons.node',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        configResolved: (config) => {
            state.config = config;
            state.watchedFiles = new Set([normalizePath(resolve(config.root, icon))]);
            Effect.runSync(invalidate);
        },
        buildStart() {
            state.watchedFiles.forEach((file) => {
                this.addWatchFile(file);
            });
        },
        watchChange(id, { event }) {
            Effect.runSync(isDrawing(this.environment.config.root, normalizePath(id), event) ? invalidate : Effect.void);
        },
        configureServer: ({ middlewares, watcher }) => {
            state.watcher = watcher;
            watcher.add([...state.watchedFiles]);
            middlewares.use((request, response, next) => {
                const [pathname] = String.split(request.url ?? '', '?');
                const fiber = Effect.runFork(
                    Option.match(Record.get(BODIES, request.method ?? ''), {
                        onNone: () => Effect.sync(() => next()),
                        onSome: (body) =>
                            Effect.matchCause(render, {
                                onFailure: (cause) => next(Cause.squash(cause)),
                                onSuccess: ({ assets }) => Option.match(Record.get(assets, pathname), { onNone: () => next(), onSome: ({ type, bytes }) => response.setHeader('Content-Type', type).setHeader('Content-Length', bytes.byteLength).setHeader('Cache-Control', cacheControl).end(body(bytes)) }),
                            }),
                    }),
                );
                response.once('close', () => {
                    fiber.interruptUnsafe();
                });
            });
        },
        hotUpdate({ type, file, modules }) {
            const { config, hot } = this.environment;
            const reload = isDrawing(config.root, file, type);
            (reload ? hot : undefined)?.send({ type: 'full-reload', path: '*', triggeredBy: file });
            return reload ? [] : modules;
        },
        generateBundle() {
            return Effect.gen({ self: this }, function* () {
                const { assets } = yield* render;
                state.watchedFiles.forEach((file) => {
                    this.addWatchFile(file);
                });
                Record.values(assets).forEach(({ name, bytes }) => {
                    this.emitFile({ type: 'asset', fileName: name, source: bytes });
                });
            }).pipe(Effect.runPromise);
        },
        transformIndexHtml: () => render.pipe(Effect.map(Struct.get('tags')), Effect.runPromise),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { siteIcons };
