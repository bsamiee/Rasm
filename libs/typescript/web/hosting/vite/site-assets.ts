import { Buffer } from 'node:buffer';
import { parse, posix, resolve } from 'node:path';
import { ColorScheme } from '@rasm/color/scheme';
import { MasterFile } from '@rasm/iconography/source/file';
import { Array, Cause, Duration, Effect, Exit, Function, Layer, Option, Record, Schema, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { normalizePath, type Plugin, type ResolvedConfig, type ViteDevServer } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';
import { HostingError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEB_MANIFEST = 'manifest.webmanifest';

// --- [MODELS] --------------------------------------------------------------------------

const ManifestJson = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveBase = (base: string): string => (base.endsWith('/') ? base : `${base}/`);

// --- [COMPOSITION] ---------------------------------------------------------------------

const services = Layer.unwrap(Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: HostingError.of({ _tag: 'Failed' }, '@effect/platform-node/NodeServices') }).pipe(Effect.map(({ layer }) => Layer.merge(layer, Digest.layerWebCrypto))));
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
    const isMaster = (root: string, file: string) =>
        posix.dirname(file) === normalizePath(resolve(root, iconFile.dir)) && Option.exists(Option.all([Schema.decodeUnknownOption(MasterFile.Name)(iconFile.base), Schema.decodeUnknownOption(MasterFile.Name)(posix.basename(file))]), ([named, changed]) => named.stem === changed.stem);
    const [built, invalidate] = Effect.runSync(
        Effect.gen(function* () {
            const config = yield* Effect.fromNullishOr(state.config);
            const failed = HostingError.of({ _tag: 'Failed' }, icon);
            const base = resolveBase(config.base);
            const [{ Icon }, { Renderer }, { Theme }, { instructions }, { generateManifestIconsEntry }, { minimal2023Preset }] = yield* Effect.tryPromise({
                try: () =>
                    Promise.all([
                        import('@rasm/iconography/source/icon'),
                        import('@rasm/iconography/rendition/renderer.node'),
                        import('@rasm/iconography/rendition/theme'),
                        import('@vite-pwa/assets-generator/api/instructions'),
                        import('@vite-pwa/assets-generator/api/generate-manifest-icons-entry'),
                        import('@vite-pwa/assets-generator/presets/minimal-2023'),
                    ]),
                catch: failed,
            });
            const themes = Record.map(colors, (pair) => Theme.make({ color: pair.fill }));
            const [renderer, family] = yield* Effect.all([Effect.provide(Renderer, Renderer.layer), Schema.decodeUnknownEffect(MasterFile.Name)(iconFile.base).pipe(Effect.flatMap(({ stem }) => Icon.fromDirectory(resolve(config.root, iconFile.dir), stem)))]).pipe(Effect.mapError(failed));
            const [light, adaptive] = yield* Effect.all([renderer.svg(family, { theme: themes.light }), Effect.when(renderer.svg(family, { theme: themes }), Effect.succeed(hex.light.fill !== hex.dark.fill))]).pipe(Effect.mapError(failed));
            const resizeOptions = { background: hex.light.background, fit: 'contain' as const };
            const unsized = manifest === undefined && { sizes: [] };
            const generated = yield* Effect.tryPromise({
                try: () =>
                    instructions({
                        imageResolver: Function.constant(Buffer.from(light)),
                        imageName: iconFile.base,
                        preset: {
                            transparent: { ...minimal2023Preset.transparent, ...unsized, padding: 0 },
                            maskable: { ...minimal2023Preset.maskable, ...unsized, resizeOptions },
                            apple: { ...minimal2023Preset.apple, padding: 0, resizeOptions },
                        },
                        faviconPreset: '2023',
                        htmlLinks: { xhtml: false, includeId: false },
                        basePath: base,
                        resolveSvgName: Function.identity,
                    }),
                catch: failed,
            });
            const icons = yield* Effect.forEach(
                Record.values({ ...generated.favicon, ...generated.apple, ...generated.transparent, ...generated.maskable }),
                (asset) => Effect.tryPromise({ try: () => (asset.name === iconFile.base ? Promise.resolve(Buffer.from(Option.getOrElse(adaptive, () => light))) : asset.buffer()), catch: HostingError.of({ _tag: 'Failed' }, asset.name) }).pipe(Effect.map((source) => ({ ...asset, source }))),
                { concurrency: 'unbounded' },
            );
            const published = yield* Effect.forEach(Array.fromNullishOr(manifest), (declared) =>
                Schema.encodeEffect(ManifestJson)({ short_name: declared.name, display: 'standalone', start_url: base, theme_color: hex.light.background, background_color: hex.light.background, ...declared, ...generateManifestIconsEntry('object', generated) }).pipe(
                    Effect.orDie,
                    Effect.map((json) => ({ url: `${base}${WEB_MANIFEST}`, name: WEB_MANIFEST, mimeType: 'application/manifest+json', source: Buffer.from(json) })),
                ),
            );
            const metas =
                hex.light.background === hex.dark.background
                    ? [
                          { name: 'theme-color', content: hex.light.background },
                          { name: 'color-scheme', content: `only ${ColorScheme.mode(colors.light.background)}` },
                      ]
                    : [...Record.collect(hex, (mode, pair) => ({ name: 'theme-color', content: pair.background, media: `(prefers-color-scheme: ${mode})` })), { name: 'color-scheme', content: Record.keys(hex).join(' ') }];
            const sources = Array.getSomes(family.masters.map(Struct.get('sourcePath'))).map(normalizePath);
            state.watched = state.watched.union(new Set(sources));
            state.watcher?.add(sources);
            return {
                assets: Record.fromIterableWith([...icons, ...published], (entry) => [entry.url, entry]),
                tags: Record.collect({ link: [...icons.flatMap(({ linkObject }) => (linkObject === undefined ? [] : [Struct.omit(linkObject, ['id'])])), ...published.map(({ url }) => ({ rel: 'manifest', href: url }))], meta: metas }, (tag, attributes) =>
                    attributes.map((attrs) => ({ tag, attrs, injectTo: 'head' as const })),
                ).flat(),
            };
        }).pipe(
            Effect.provide(services),
            Effect.cachedInvalidateWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        ),
    );
    return {
        name: '@rasm/web-hosting/vite/site-assets',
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
            if (isMaster(this.environment.config.root, file) || state.watched.has(file)) {
                Effect.runSync(invalidate);
            }
        },
        configureServer: ({ config, middlewares, watcher }) =>
            Effect.gen(function* () {
                const [{ defaultAssetName, toResolvedSize }, { minimal2023Preset }] = yield* Effect.tryPromise({
                    try: () => Promise.all([import('@vite-pwa/assets-generator'), import('@vite-pwa/assets-generator/presets/minimal-2023')]),
                    catch: HostingError.of({ _tag: 'Failed' }, '@vite-pwa/assets-generator'),
                });
                const paths = new Set(
                    [iconFile.base, WEB_MANIFEST, ...Record.collect(Struct.pick(minimal2023Preset, ['transparent', 'maskable', 'apple']), (kind, { sizes, favicons = [] }) => [...sizes.map((size) => defaultAssetName(kind, toResolvedSize(size))), ...favicons.map(([, name]) => name)]).flat()].map(
                        (name) => `${resolveBase(config.base)}${name}`,
                    ),
                );
                const context = yield* Effect.context();
                state.watcher = watcher;
                watcher.add([...state.watched]);
                middlewares.use((request, response, next) => {
                    const [pathname] = String.split(request.url ?? '', '?');
                    if ((request.method !== 'GET' && request.method !== 'HEAD') || !paths.has(pathname)) {
                        next();
                        return;
                    }
                    const fiber = Effect.runForkWith(context)(
                        built.pipe(
                            Effect.matchCause({
                                onFailure: (cause) => next(Cause.squash(cause)),
                                onSuccess: ({ assets }) =>
                                    Option.match(Record.get(assets, pathname), {
                                        onNone: () => next(),
                                        onSome: ({ mimeType, source }) =>
                                            response
                                                .setHeader('Content-Type', mimeType)
                                                .setHeader('Content-Length', source.byteLength)
                                                .setHeader('Cache-Control', 'no-cache')
                                                .end(request.method === 'HEAD' ? undefined : source),
                                    }),
                            }),
                        ),
                    );
                    response.once('close', () => {
                        fiber.interruptUnsafe();
                    });
                });
            }).pipe(Effect.runPromise),
        hotUpdate({ file, modules }) {
            const { config, hot } = this.environment;
            if (isMaster(config.root, file) || state.watched.has(file)) {
                hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                return [];
            }
            return modules;
        },
        generateBundle() {
            return Effect.gen({ self: this }, function* () {
                const { assets } = yield* built;
                state.watched.forEach((file) => {
                    this.addWatchFile(file);
                });
                Record.values(assets).forEach(({ name, source }) => {
                    this.emitFile({ type: 'asset', fileName: name, source });
                });
            }).pipe(Effect.runPromise);
        },
        transformIndexHtml: () => built.pipe(Effect.map(Struct.get('tags')), Effect.runPromise),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { siteAssets };
