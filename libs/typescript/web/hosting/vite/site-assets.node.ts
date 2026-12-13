import { parse, posix, resolve } from 'node:path';
import { ColorScheme } from '@rasm/color/theme/scheme';
import { CacheControl } from '@rasm/http/message/cache-control';
import { MasterFile } from '@rasm/iconography/source/master-file';
import { Array, Cause, Duration, Effect, Exit, Function, Layer, Option, Record, Result, Schema, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Mime } from 'effect/http';
import { normalizePath, type Plugin, type ResolvedConfig, type ViteDevServer } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';
import { HostingError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEB_MANIFEST = 'manifest.webmanifest';
const SIZES = { favicon: [48], touch: 180, any: [64, 192, 512], maskable: [512], monochrome: [512] } as const;
const BODIES: Record.ReadonlyRecord<string, (bytes: Uint8Array) => Uint8Array | undefined> = { GET: Function.identity, HEAD: Function.constUndefined };

// --- [MODELS] --------------------------------------------------------------------------

const encodeManifest = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));

// --- [COMPOSITION] ---------------------------------------------------------------------

const services = Layer.unwrap(Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: HostingError.from({ _tag: 'Unavailable' }, '@effect/platform-node/NodeServices') }).pipe(Effect.map(({ layer }) => Layer.merge(layer, Digest.layerWebCrypto))));
const parseIconName = Schema.decodeUnknownOption(MasterFile.Name);
const decodeIconName = Schema.decodeUnknownEffect(MasterFile.Name);
const cacheControl = Schema.encodeSync(CacheControl)({ 'no-cache': true });

const siteAssets = ({
    scheme,
    fill,
    background,
    icon,
    manifest,
}: {
    readonly scheme: ColorScheme;
    readonly fill: Parameters<ColorScheme['token']>[0];
    readonly background: Parameters<ColorScheme['token']>[0];
    readonly icon: typeof MasterFile.Name.Encoded;
    readonly manifest?: Omit<WebAppManifest, 'icons'> & { readonly name: string };
}): Plugin => {
    const iconFile = parse(icon);
    const colors = Record.map(Struct.pick(scheme, ['light', 'dark']), (roles) => ({ fill: roles[fill], background: roles[background] }));
    const hex = Record.map(colors, (pair) => Record.map(pair, (color) => color.toHex()));
    const state: { config?: ResolvedConfig; watched: ReadonlySet<string>; watcher?: ViteDevServer['watcher'] } = { watched: new Set() };
    const named = parseIconName(iconFile.base);
    const isMaster = (root: string, file: string) =>
        posix.dirname(file) === normalizePath(resolve(root, iconFile.dir)) && Option.exists(Option.flatMap(named, (source) => Option.map(parseIconName(posix.basename(file)), (changed) => source.stem === changed.stem)), Boolean);
    const [built, invalidate] = Effect.runSync(
        Effect.gen(function* () {
            const config = yield* Effect.fromNullishOr(state.config);
            const invalid = HostingError.from({ _tag: 'Invalid' }, icon);
            const base = config.base.endsWith('/') ? config.base : `${config.base}/`;
            const [{ Icon }, { ResvgRenderer }, { Theme }, { WebIcons }] = yield* Effect.tryPromise({
                try: () => Promise.all([import('@rasm/iconography/icon'), import('@rasm/iconography/rendition/renderer.node'), import('@rasm/iconography/rendition/theme'), import('@rasm/iconography/platforms/web')]),
                catch: HostingError.from({ _tag: 'Unavailable' }, icon),
            });
            const themes = Record.map(colors, (pair) => Theme.make({ color: pair.fill }));
            const family = yield* decodeIconName(iconFile.base).pipe(
                Effect.flatMap(({ stem }) => Icon.fromDirectory(resolve(config.root, iconFile.dir), stem)),
                Effect.mapError(invalid),
            );
            const web = yield* WebIcons.build(family, { theme: hex.light.fill === hex.dark.fill ? themes.light : themes, background: colors.light.background, sizes: SIZES, base }).pipe(Effect.provide(ResvgRenderer.layer), Effect.mapError(invalid));
            const published = yield* Effect.forEach(Array.fromNullishOr(manifest), (declared) =>
                Effect.all([encodeManifest({ short_name: declared.name, display: 'standalone', start_url: base, theme_color: hex.light.background, background_color: hex.light.background, ...declared, icons: web.manifest }), Effect.fromOption(Mime.getType(WEB_MANIFEST))]).pipe(
                    Effect.orDie,
                    Effect.map(([json, type]) => ({ name: WEB_MANIFEST, bytes: new TextEncoder().encode(json), type })),
                ),
            );
            const links = [...web.links.map(({ rel, href, type, sizes }) => ({ rel, href, ...Record.getSomes({ type, sizes }) })), ...published.map(({ name }) => ({ rel: 'manifest', href: `${base}${name}` }))];
            const referenced = new Set([...links.map(Struct.get('href')), ...published.flatMap(() => web.manifest.map(Struct.get('src')))]);
            const metas =
                hex.light.background === hex.dark.background
                    ? [
                          { name: 'theme-color', content: hex.light.background },
                          { name: 'color-scheme', content: `only ${ColorScheme.mode(colors.light.background)}` },
                      ]
                    : [...Record.collect(hex, (mode, pair) => ({ name: 'theme-color', content: pair.background, media: `(prefers-color-scheme: ${mode})` })), { name: 'color-scheme', content: Record.keys(hex).join(' ') }];
            const sources = Array.filterMap(family.masters, ({ sourcePath }) => Result.fromOption(sourcePath, Function.constVoid)).map(normalizePath);
            state.watched = state.watched.union(new Set(sources));
            state.watcher?.add(sources);
            return {
                assets: Record.filter(
                    Record.fromIterableWith([...Record.collect(web.files, (name, file) => ({ name, ...file })), ...published], (entry) => [`${base}${entry.name}`, entry]),
                    (_, url) => referenced.has(url),
                ),
                tags: Record.collect({ link: links, meta: metas }, (tag, attributes) => attributes.map((attrs) => ({ tag, attrs, injectTo: 'head' as const }))).flat(),
            };
        }).pipe(
            Effect.provide(services),
            Effect.cachedInvalidateWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        ),
    );
    return {
        name: '@rasm/web-hosting/vite/site-assets.node',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        configResolved: (config) => {
            state.config = config;
            state.watched = new Set([normalizePath(resolve(config.root, icon))]);
            Effect.runSync(invalidate);
        },
        buildStart() {
            state.watched.forEach((file) => {
                this.addWatchFile(file);
            });
        },
        watchChange(id) {
            const file = normalizePath(id);
            Effect.runSync(invalidate.pipe(Effect.when(Effect.sync(() => isMaster(this.environment.config.root, file) || state.watched.has(file)))));
        },
        configureServer: ({ middlewares, watcher }) => {
            state.watcher = watcher;
            watcher.add([...state.watched]);
            middlewares.use((request, response, next) => {
                const [pathname] = String.split(request.url ?? '', '?');
                const fiber = Effect.runFork(
                    Record.get(BODIES, request.method ?? '').pipe(
                        Option.match({
                            onNone: () => Effect.sync(() => next()),
                            onSome: (body) =>
                                built.pipe(
                                    Effect.matchCause({
                                        onFailure: (cause) => next(Cause.squash(cause)),
                                        onSuccess: ({ assets }) =>
                                            Option.match(Record.get(assets, pathname), {
                                                onNone: () => next(),
                                                onSome: ({ type, bytes }) => response.setHeader('Content-Type', type).setHeader('Content-Length', bytes.byteLength).setHeader('Cache-Control', cacheControl).end(body(bytes)),
                                            }),
                                    }),
                                ),
                        }),
                    ),
                );
                response.once('close', () => {
                    fiber.interruptUnsafe();
                });
            });
        },
        hotUpdate({ file, modules }) {
            const { config, hot } = this.environment;
            return Effect.sync(() => hot.send({ type: 'full-reload', path: '*', triggeredBy: file })).pipe(Effect.as(Array.empty<(typeof modules)[number]>()), Effect.when(Effect.sync(() => isMaster(config.root, file) || state.watched.has(file))), Effect.map(Option.getOrElse(() => modules)), Effect.runSync);
        },
        generateBundle() {
            return Effect.gen({ self: this }, function* () {
                const { assets } = yield* built;
                state.watched.forEach((file) => {
                    this.addWatchFile(file);
                });
                Record.values(assets).forEach(({ name, bytes }) => {
                    this.emitFile({ type: 'asset', fileName: name, source: bytes });
                });
            }).pipe(Effect.runPromise);
        },
        transformIndexHtml: () => built.pipe(Effect.map(Struct.get('tags')), Effect.runPromise),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { siteAssets };
