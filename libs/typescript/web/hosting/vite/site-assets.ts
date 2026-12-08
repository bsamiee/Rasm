import { Buffer } from 'node:buffer';
import { parse, posix, resolve } from 'node:path';
import { MasterFile } from '@rasm/iconography/source/file';
import { Array, Cause, Duration, Effect, Equal, Exit, FileSystem, Function, Layer, Match, Number, Option, Order, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import type { Declaration, MediaCondition, MediaQuery, Rule, StyleSheet, TokenOrValue } from 'lightningcss';
import { normalizePath, type Plugin, preprocessCSS, type ResolvedConfig, type ViteDevServer } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';
import { HostingError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

interface SiteAssetsOptions {
    readonly stylesheet: string;
    readonly fill: `--${string}`;
    readonly background: `--${string}`;
    readonly icon: typeof MasterFile.Name.Encoded;
    readonly manifest?: Omit<WebAppManifest, 'icons'> & { readonly name: string };
}
interface Declared {
    readonly layer: readonly string[] | undefined;
    readonly schemes: readonly (typeof Scheme.Type)[];
    readonly important: boolean;
    readonly specificity: number;
    readonly properties: readonly (readonly [string, TokenOrValue[]])[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEB_MANIFEST = 'manifest.webmanifest';

// --- [MODELS] --------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark']);
const ManifestJson = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveBase = (base: string): string => (base.endsWith('/') ? base : `${base}/`);
const prefixes = (layer: readonly string[]) => layer.map((_, depth) => layer.slice(0, depth + 1).join('.'));
const invert = (schemes: readonly (typeof Scheme.Type)[]) => (Array.isReadonlyArrayNonEmpty(schemes) ? Array.difference(Scheme.literals, schemes) : schemes);
const mediaSchemes = (query: MediaQuery | MediaCondition | null | undefined): readonly (typeof Scheme.Type)[] =>
    Match.value(query).pipe(
        Match.when(Predicate.isNullish, () => Scheme.literals),
        Match.when({ mediaType: (type: string) => ['all', 'screen'].includes(String.toLowerCase(type)) }, ({ condition, qualifier }) => (qualifier === 'not' ? invert(mediaSchemes(condition)) : mediaSchemes(condition))),
        Match.when({ type: 'feature', value: { type: 'plain', name: 'prefers-color-scheme', value: { type: 'ident' } } }, ({ value }) => Scheme.literals.filter((scheme) => scheme === String.toLowerCase(value.value.value))),
        Match.when({ type: 'not' }, ({ value }) => invert(mediaSchemes(value))),
        Match.when({ type: 'operation', operator: 'and' }, ({ conditions }) => conditions.map(mediaSchemes).reduce<readonly (typeof Scheme.Type)[]>((held, next) => Array.intersection(held, next), Scheme.literals)),
        Match.orElse(() => []),
    );
const sanitize = (tokens: readonly TokenOrValue[]): TokenOrValue[] =>
    tokens.map((token) =>
        Match.value(token).pipe(
            Match.when({ type: 'var' }, ({ value: { name, fallback } }): TokenOrValue => ({ type: 'var', value: { name: Predicate.isNullish(name.from) ? { ident: name.ident } : name, ...(Predicate.isNotNullish(fallback) && { fallback: sanitize(fallback) }) } })),
            Match.when({ type: 'function' }, ({ value }): TokenOrValue => ({ type: 'function', value: { ...value, arguments: sanitize(value.arguments) } })),
            Match.orElse(() => token),
        ),
    );
const cascade = (rules: readonly Rule[], schemes: readonly (typeof Scheme.Type)[], layer: readonly string[]): readonly Declared[] => [
    { layer, schemes, important: false, specificity: 0, properties: [] },
    ...rules.flatMap(
        Match.type<Rule>().pipe(
            Match.withReturnType<readonly Declared[]>(),
            Match.discriminators('type')({
                'layer-statement': ({ value }) => value.names.flatMap((name) => cascade([], schemes, [...layer, ...name])),
                'layer-block': ({ value }) => cascade(value.rules, schemes, [...layer, ...(value.name ?? [`${value.loc.line}:${value.loc.column}`])]),
                media: ({ value }) =>
                    Array.match(Predicate.isTupleOf(value.query.mediaQueries, 1) ? Array.intersection(schemes, mediaSchemes(value.query.mediaQueries[0])) : [], {
                        onEmpty: Array.empty,
                        onNonEmpty: (scoped) => cascade(value.rules, scoped, layer),
                    }),
                property: ({ value: { name, initialValue } }) =>
                    Match.value(initialValue)
                        .pipe(
                            Match.when({ type: 'token-list' }, ({ value }) => [sanitize(value)]),
                            Match.when({ type: 'color' }, (color) => [[color]]),
                            Match.orElse(() => []),
                        )
                        .map((tokens) => ({ layer: undefined, schemes: Scheme.literals, important: false, specificity: 0, properties: [[name, tokens]] })),
                style: ({ value: { selectors, declarations } }) =>
                    Array.match(
                        Array.filterMap(selectors, (selector) =>
                            Result.all(
                                selector.map((component) =>
                                    Match.value(component).pipe(
                                        Match.when({ type: 'type', name: (name: string) => String.toLowerCase(name) === 'html' }, () => 1),
                                        Match.when({ type: 'pseudo-class', kind: Match.is('root', 'host') }, () => 10),
                                        Match.result,
                                    ),
                                ),
                            ).pipe(Result.map(Number.sumAll)),
                        ),
                        {
                            onEmpty: Array.empty,
                            onNonEmpty: (specificities) =>
                                Record.collect({ declarations: false, importantDeclarations: true }, (key, important) => ({
                                    layer,
                                    schemes,
                                    important,
                                    specificity: Array.max(specificities, Order.Number),
                                    properties: Array.filterMap(
                                        declarations?.[key] ?? [],
                                        Match.type<Declaration>().pipe(
                                            Match.when({ property: 'custom', value: { name: String.startsWith('--') } }, ({ value }) => [value.name, sanitize(value.value)] as const),
                                            Match.result,
                                        ),
                                    ),
                                })),
                        },
                    ),
            }),
            Match.orElse(() => []),
        ),
    ),
];
const resolveThemeColors = Effect.fnUntraced(function* (config: ResolvedConfig, { stylesheet, fill, background }: SiteAssetsOptions) {
    const path = resolve(config.root, stylesheet);
    const failed = HostingError.of({ _tag: 'Failed' }, stylesheet);
    const fs = yield* FileSystem.FileSystem;
    const [code, [{ Features, transform, transformStyleAttribute }, { Color }, { ColorScheme }]] = yield* Effect.all(
        [fs.readFileString(path).pipe(Effect.mapError(failed)), Effect.tryPromise({ try: () => Promise.all([import('lightningcss'), import('@rasm/color/color'), import('@rasm/color/scheme')]), catch: failed })],
        {
            concurrency: 'unbounded',
        },
    );
    const preprocessed = yield* Effect.tryPromise({ try: () => preprocessCSS(code, path, config), catch: failed });
    const sheet = yield* Effect.try({ try: () => transform({ filename: path, code: Buffer.from(preprocessed.code), include: Features.Nesting }).code, catch: failed }).pipe(
        Effect.flatMap((lowered) =>
            Effect.callback<StyleSheet>((resume) => {
                transform({ filename: path, code: lowered, visitor: { StyleSheet: (parsed) => resume(Effect.succeed(parsed)) } });
            }),
        ),
    );
    const entries = cascade(sheet.rules, Scheme.literals, []);
    const known = Array.dedupe(entries.flatMap(({ layer = [] }) => prefixes(layer)));
    const byLayer = Order.mapInput(Order.Array(Order.Number), ({ layer }: Declared) => (layer === undefined ? [] : [...prefixes(layer).map((name) => known.indexOf(name)), Infinity]));
    const ranked = entries.toSorted(Order.combineAll<Declared>([Order.mapInput(Order.Boolean, Struct.get('important')), (self, that) => (self.important ? byLayer(that, self) : byLayer(self, that)), Order.mapInput(Order.Number, Struct.get('specificity'))]));
    const resolveScheme = (scheme: typeof Scheme.Type) => {
        const values = new Map(ranked.filter(({ schemes }) => schemes.includes(scheme)).flatMap(Struct.get('properties')));
        const expand = (css: string, passes: number): string => {
            const next = new TextDecoder()
                .decode(
                    transformStyleAttribute({
                        code: Buffer.from(`color: ${css}`),
                        visitor: {
                            Variable: ({ name, fallback }) => values.get(name.ident) ?? (Predicate.isNotNullish(fallback) ? sanitize(fallback) : undefined),
                            Color: (color) =>
                                Match.value(color).pipe(
                                    Match.when({ type: 'light-dark' }, (pair) => pair[scheme]),
                                    Match.orElse(Function.constUndefined),
                                ),
                        },
                    }).code,
                )
                .replace(/^color:\s*/u, '')
                .trim();
            return next === css || passes === 1 || next.split('var(').length > 65 ? next : expand(next, passes - 1);
        };
        return Effect.all(
            Record.map({ fill, background }, (property) => {
                const unresolved = HostingError.of({ _tag: 'Failed' }, `${stylesheet} ${scheme} ${property}`);
                return Effect.try({ try: () => expand(`var(${property})`, 16), catch: unresolved }).pipe(Effect.flatMap((css) => Color.parse(css).pipe(Effect.fromResult, Effect.mapError(unresolved))));
            }),
        );
    };
    const colors = yield* Effect.all({ light: resolveScheme('light'), dark: resolveScheme('dark') });
    return { colors, hex: Record.map(colors, (pair) => Record.map(pair, (color) => color.toHex())), dominant: ColorScheme.mode(colors.light.background), deps: preprocessed.deps?.values().map(normalizePath).toArray() ?? [] };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const services = Layer.unwrap(Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: HostingError.of({ _tag: 'Failed' }, '@effect/platform-node/NodeServices') }).pipe(Effect.map(({ layer }) => Layer.merge(layer, Digest.layerWebCrypto))));
const siteAssets = (options: SiteAssetsOptions): Plugin => {
    const { icon, manifest } = options;
    const iconFile = parse(icon);
    const state: { config?: ResolvedConfig; hex?: Effect.Success<ReturnType<typeof resolveThemeColors>>['hex']; watched: ReadonlySet<string>; watcher?: ViteDevServer['watcher'] } = { watched: new Set() };
    const watch = (files: readonly string[]) => {
        state.watched = state.watched.union(new Set(files));
        state.watcher?.add(files);
    };
    const isMaster = (root: string, file: string) =>
        posix.dirname(file) === normalizePath(resolve(root, iconFile.dir)) && Option.exists(Option.all([Schema.decodeUnknownOption(MasterFile.Name)(iconFile.base), Schema.decodeUnknownOption(MasterFile.Name)(posix.basename(file))]), ([named, changed]) => named.stem === changed.stem);
    const [built, invalidate] = Effect.runSync(
        Effect.gen(function* () {
            const config = yield* Effect.fromNullishOr(state.config);
            const failed = HostingError.of({ _tag: 'Failed' }, icon);
            const base = resolveBase(config.base);
            const [{ colors, hex, dominant, deps }, [{ Icon }, { Renderer }, { Theme }, { instructions }, { generateManifestIconsEntry }, { minimal2023Preset }]] = yield* Effect.all(
                [
                    resolveThemeColors(config, options),
                    Effect.tryPromise({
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
                    }),
                ],
                { concurrency: 'unbounded' },
            );
            const themes = Record.map(colors, ({ fill }) => Theme.make({ color: fill }));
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
                          { name: 'color-scheme', content: `only ${dominant}` },
                      ]
                    : [...Record.collect(hex, (scheme, { background }) => ({ name: 'theme-color', content: background, media: `(prefers-color-scheme: ${scheme})` })), { name: 'color-scheme', content: Scheme.literals.join(' ') }];
            watch([...deps, ...Array.getSomes(family.masters.map(Struct.get('sourcePath'))).map(normalizePath)]);
            state.hex = hex;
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
            state.watched = new Set([icon, options.stylesheet].map((file) => normalizePath(resolve(config.root, file))));
            Effect.runSync(invalidate);
        },
        buildStart() {
            state.watched.forEach((file) => {
                this.addWatchFile(file);
            });
        },
        watchChange(id) {
            const file = normalizePath(id);
            const { root, command } = this.environment.config;
            if (isMaster(root, file) || (command === 'build' && state.watched.has(file))) {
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
            const reload = () => {
                hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                return [];
            };
            if (isMaster(config.root, file)) {
                return reload();
            }
            return state.watched.has(file)
                ? Effect.gen(function* () {
                      const { hex, deps } = yield* resolveThemeColors(config, options).pipe(Effect.provide(services));
                      const previous = state.hex;
                      watch(deps);
                      state.hex = hex;
                      if (Equal.equals(previous, hex)) {
                          return modules;
                      }
                      yield* invalidate;
                      return previous === undefined ? modules : reload();
                  }).pipe(
                      Effect.orElseSucceed(() => modules),
                      Effect.runPromise,
                  )
                : modules;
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
