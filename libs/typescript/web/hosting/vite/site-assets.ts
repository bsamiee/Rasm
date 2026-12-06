import { Buffer } from 'node:buffer';
import { basename, parse as parsePath, posix, resolve } from 'node:path';
import type { Color } from '@rasm/color/color';
import { Array, Cause, Duration, Effect, Exit, FileSystem, Function, Layer, ManagedRuntime, Match, Option, Order, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import type { Declaration, MediaCondition, MediaQuery, Rule, Selector, StyleSheet, TokenOrValue, transformStyleAttribute } from 'lightningcss';
import { type HtmlTagDescriptor, normalizePath, type Plugin, preprocessCSS, type ResolvedConfig } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface SiteAssetsOptions {
    readonly stylesheet: string;
    readonly fill: `--${string}`;
    readonly background: `--${string}`;
    readonly icon: `${string}.svg`;
    readonly manifest?: Omit<WebAppManifest, 'icons'> & { readonly name: string };
}
interface LayerNode {
    readonly index: number;
    readonly children: Map<string, LayerNode>;
}
type ColorSchemeScope = typeof Scheme.Type | 'all' | 'none';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEB_MANIFEST = 'manifest.webmanifest';
const INVERT_SCHEME = { light: 'dark', dark: 'light', all: 'none', none: 'none' } as const satisfies Record<ColorSchemeScope, ColorSchemeScope>;

// --- [MODELS] --------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark']);
const WebManifest = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadModule = <T>(loader: () => Promise<T>, onError: (cause?: unknown) => HostingError) => Effect.tryPromise({ try: loader, catch: onError });

// --- [CSS]

const DECODER = new TextDecoder();
const MAX_TOKEN_PASSES = 16;
const MAX_PASS_SUBSTITUTIONS = 64;

const sanitizeTokens = (tokens: readonly TokenOrValue[]): readonly TokenOrValue[] =>
    tokens.map((token): TokenOrValue =>
        Match.value(token).pipe(
            Match.when({ type: 'var' }, ({ value: { name, fallback } }) => ({
                type: 'var' as const,
                value: {
                    name: Predicate.isNullish(name.from) ? { ident: name.ident } : { ident: name.ident, from: name.from },
                    ...(Predicate.isNullish(fallback) ? {} : { fallback: [...sanitizeTokens(fallback)] }),
                },
            })),
            Match.when({ type: 'function' }, ({ value: { name, arguments: args } }) => ({
                type: 'function' as const,
                value: { name, arguments: [...sanitizeTokens(args)] },
            })),
            Match.orElse(() => token),
        ),
    );
const rootSelectorSpecificity = (selector: Selector): Result.Result<number, void> => {
    const [first, second, extra] = selector;
    if (first === undefined || extra !== undefined) {
        return Result.failVoid;
    }
    if (second === undefined) {
        if (first.type === 'type' && String.toLowerCase(first.name) === 'html') {
            return Result.succeed(1);
        }
        return first.type === 'pseudo-class' && (first.kind === 'root' || first.kind === 'host') ? Result.succeed(10) : Result.failVoid;
    }
    return first.type === 'type' && String.toLowerCase(first.name) === 'html' && second.type === 'pseudo-class' && second.kind === 'root' ? Result.succeed(11) : Result.failVoid;
};
const combineScopes = (acc: ColorSchemeScope, next: ColorSchemeScope): ColorSchemeScope => {
    if (acc === 'none' || next === 'none') {
        return 'none';
    }
    if (acc === 'all') {
        return next;
    }
    return next === 'all' || next === acc ? acc : 'none';
};
const extractColorSchemeCondition = (condition: MediaCondition): ColorSchemeScope =>
    Match.value(condition).pipe(
        Match.when({ type: 'feature' }, ({ value: feature }) => {
            if (feature.type === 'plain' && feature.name === 'prefers-color-scheme' && feature.value.type === 'ident') {
                const ident = String.toLowerCase(feature.value.value);
                return Schema.is(Scheme)(ident) ? ident : 'none';
            }
            return 'none';
        }),
        Match.when({ type: 'not' }, ({ value }) => INVERT_SCHEME[extractColorSchemeCondition(value)]),
        Match.when({ type: 'operation', operator: 'and' }, ({ conditions }) => conditions.reduce<ColorSchemeScope>((acc, sub) => combineScopes(acc, extractColorSchemeCondition(sub)), 'all')),
        Match.orElse(() => 'none' as const),
    );
const matchMediaColorScheme = (queries: readonly MediaQuery[]): ColorSchemeScope => {
    const [query, extra] = queries;
    if (query === undefined || extra !== undefined) {
        return 'none';
    }
    const mediaType = String.toLowerCase(query.mediaType);
    if (mediaType !== 'all' && mediaType !== 'screen') {
        return 'none';
    }
    const scope: ColorSchemeScope = Predicate.isNullish(query.condition) ? 'all' : extractColorSchemeCondition(query.condition);
    return query.qualifier === 'not' ? INVERT_SCHEME[scope] : scope;
};
const compareNumberPaths = Order.Array(Order.Number);
const extractRootCustomProperties = (stylesheet: StyleSheet): Readonly<Record<typeof Scheme.Type, ReadonlyMap<string, readonly TokenOrValue[]>>> => {
    const rootLayer: LayerNode = { index: 0, children: new Map() };
    const counters = { anon: 0, order: 0 };
    const registerLayerPath = (segments: readonly string[]): readonly number[] => {
        let node = rootLayer;
        const path: number[] = [];
        for (const segment of segments) {
            const current = node;
            node = current.children.getOrInsertComputed(segment, () => ({ index: current.children.size, children: new Map() }));
            path.push(node.index);
        }
        return path;
    };
    const candidates: {
        readonly scheme: typeof Scheme.Type;
        readonly name: string;
        readonly tokens: readonly TokenOrValue[];
        readonly important: boolean;
        readonly layerPath: readonly number[];
        readonly specificity: number;
        readonly order: number;
    }[] = [];
    const pushCandidate = (schemes: readonly (typeof Scheme.Type)[], name: string, tokens: readonly TokenOrValue[], important: boolean, layerPath: readonly number[], specificity: number) => {
        for (const scheme of schemes) {
            candidates.push({ scheme, name, tokens, important, layerPath, specificity, order: (counters.order += 1) });
        }
    };
    const recordDeclarations = (declarations: readonly Declaration[], schemeScope: typeof Scheme.Type | undefined, important: boolean, layerPath: readonly number[], specificity: number) => {
        const schemes = schemeScope === undefined ? Scheme.literals : [schemeScope];
        for (const decl of declarations) {
            if (decl.property === 'custom' && decl.value.name.startsWith('--')) {
                pushCandidate(schemes, decl.value.name, sanitizeTokens(decl.value.value), important, layerPath, specificity);
            }
        }
    };
    const walk = (rules: readonly Rule[], schemeScope: typeof Scheme.Type | undefined, currentLayerSegments: readonly string[]) => {
        for (const rule of rules) {
            if (rule.type === 'layer-statement') {
                for (const nameParts of rule.value.names) {
                    registerLayerPath([...currentLayerSegments, ...nameParts]);
                }
            } else if (rule.type === 'layer-block') {
                const nextSegments = [...currentLayerSegments, ...(rule.value.name ?? [`__anon_${(counters.anon += 1)}`])];
                registerLayerPath(nextSegments);
                walk(rule.value.rules, schemeScope, nextSegments);
            } else if (rule.type === 'media') {
                const scope = matchMediaColorScheme(rule.value.query.mediaQueries);
                if (scope !== 'none' && (scope === 'all' || schemeScope === undefined || schemeScope === scope)) {
                    walk(rule.value.rules, scope === 'all' ? schemeScope : scope, currentLayerSegments);
                }
            } else if (rule.type === 'property' && !Predicate.isNullish(rule.value.initialValue) && rule.value.name.startsWith('--')) {
                const { name, initialValue } = rule.value;
                const resolvedTokens = Match.value(initialValue).pipe(
                    Match.when({ type: 'token-list' }, ({ value }) => sanitizeTokens(value)),
                    Match.when({ type: 'color' }, ({ value }) => [{ type: 'color' as const, value }]),
                    Match.orElse(() => undefined),
                );
                if (resolvedTokens !== undefined) {
                    pushCandidate(Scheme.literals, name, resolvedTokens, false, [-1], 0);
                }
            } else if (rule.type === 'style') {
                const { selectors, declarations } = rule.value;
                const specs = Array.filterMap(selectors, rootSelectorSpecificity);
                if (Array.isArrayNonEmpty(specs)) {
                    const maxSpec = Array.max(specs, Order.Number);
                    const layerPath = currentLayerSegments.length === 0 ? [Number.POSITIVE_INFINITY] : [...registerLayerPath(currentLayerSegments), Number.POSITIVE_INFINITY];
                    recordDeclarations(declarations?.declarations ?? [], schemeScope, false, layerPath, maxSpec);
                    recordDeclarations(declarations?.importantDeclarations ?? [], schemeScope, true, layerPath, maxSpec);
                }
            }
        }
    };
    walk(stylesheet.rules, undefined, []);
    const compareCascade = Order.combineAll<(typeof candidates)[number]>([
        Order.mapInput(Order.Boolean, ({ important }) => important),
        (a, b) => (a.important ? compareNumberPaths(b.layerPath, a.layerPath) : compareNumberPaths(a.layerPath, b.layerPath)),
        Order.mapInput(Order.Number, ({ specificity }) => specificity),
        Order.mapInput(Order.Number, ({ order }) => order),
    ]);
    const buildMap = (scheme: typeof Scheme.Type) =>
        new Map(
            candidates
                .filter((entry) => entry.scheme === scheme)
                .toSorted(compareCascade)
                .map(({ name, tokens }) => [name, tokens] as const),
        );
    return { light: buildMap('light'), dark: buildMap('dark') };
};
const expandCssValue = (transformAttribute: typeof transformStyleAttribute, schemeMap: ReadonlyMap<string, readonly TokenOrValue[]>, scheme: typeof Scheme.Type, current: string) => {
    const pass = { changed: false, unresolved: false, substitutions: 0 };
    const result = transformAttribute({
        code: Buffer.from(`color: ${current}`),
        visitor: {
            Variable: (variable) => {
                if ((pass.substitutions += 1) > MAX_PASS_SUBSTITUTIONS) {
                    pass.unresolved = true;
                    return;
                }
                const replacement = schemeMap.get(variable.name.ident) ?? (Predicate.isNullish(variable.fallback) ? undefined : sanitizeTokens(variable.fallback));
                if (replacement === undefined) {
                    pass.unresolved = true;
                    return;
                }
                pass.changed = true;
                return [...replacement];
            },
            Color: (color) => {
                if (typeof color === 'string' || color.type !== 'light-dark') {
                    return;
                }
                pass.changed = true;
                return scheme === 'dark' ? color.dark : color.light;
            },
        },
    });
    const next = DECODER.decode(result.code)
        .replace(/^color:\s*/u, '')
        .trim();
    return { next, changed: pass.changed, unresolved: pass.unresolved };
};
const resolveThemeColor = (
    tools: { readonly parseColor: typeof Color.parse; readonly transformStyleAttribute: typeof transformStyleAttribute },
    declared: Readonly<Record<typeof Scheme.Type, ReadonlyMap<string, readonly TokenOrValue[]>>>,
    stylesheet: string,
    scheme: typeof Scheme.Type,
    property: `--${string}`,
): Effect.Effect<Color, HostingError> => {
    const failed = HostingError.of({ _tag: 'SiteAssetFailed' }, `${stylesheet} ${scheme} ${property}`);
    const schemeMap = declared[scheme];
    return Effect.try({
        try: () => {
            let current = `var(${property})`;
            let unresolved = false;
            for (let pass = 0; pass < MAX_TOKEN_PASSES; pass += 1) {
                const { next, changed, unresolved: stepUnresolved } = expandCssValue(tools.transformStyleAttribute, schemeMap, scheme, current);
                current = next;
                unresolved = stepUnresolved;
                if (!changed || unresolved) {
                    break;
                }
            }
            return unresolved || current.includes('var(') || current.includes('light-dark(') ? undefined : current;
        },
        catch: failed,
    }).pipe(Effect.flatMap((css) => (css === undefined ? failed() : Effect.fromResult(tools.parseColor(css)).pipe(Effect.mapError(failed)))));
};
const formatHex = (color: Color): string => color.toHex({ collapse: false });
const resolveThemeColors = Effect.fnUntraced(function* (resolved: ResolvedConfig, { stylesheet, fill, background }: Pick<SiteAssetsOptions, 'stylesheet' | 'fill' | 'background'>) {
    const fs = yield* FileSystem.FileSystem;
    const stylesheetPath = resolve(resolved.root, stylesheet);
    const failed = HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet);
    const [rawCss, { Features, transform, transformStyleAttribute: transformAttribute }, { Color }] = yield* Effect.all([fs.readFileString(stylesheetPath).pipe(Effect.mapError(failed)), loadModule(() => import('lightningcss'), failed), loadModule(() => import('@rasm/color/color'), failed)], {
        concurrency: 'unbounded',
    });
    const preprocessed = yield* Effect.tryPromise({ try: () => preprocessCSS(rawCss, stylesheetPath, resolved), catch: failed });
    const captured: { sheet?: StyleSheet } = {};
    yield* Effect.try({
        try: () => {
            const lowered = transform({ filename: stylesheetPath, code: Buffer.from(preprocessed.code), include: Features.Nesting }).code;
            transform({
                filename: stylesheetPath,
                code: lowered,
                visitor: {
                    StyleSheet: (sheet) => {
                        captured.sheet = sheet;
                    },
                },
            });
        },
        catch: failed,
    });
    const sheet = yield* Effect.fromOption(Option.fromUndefinedOr(captured.sheet), failed);
    const declared = extractRootCustomProperties(sheet);
    const resolveColor = (scheme: typeof Scheme.Type, property: `--${string}`) => resolveThemeColor({ parseColor: Color.parse, transformStyleAttribute: transformAttribute }, declared, stylesheet, scheme, property);
    const [lightFill, darkFill, lightBackground, darkBackground] = yield* Effect.all([resolveColor('light', fill), resolveColor('dark', fill), resolveColor('light', background), resolveColor('dark', background)]);
    const [lightBackgroundHex, darkBackgroundHex, lightFillHex, darkFillHex] = [formatHex(lightBackground), formatHex(darkBackground), formatHex(lightFill), formatHex(darkFill)] as const;
    const singleScheme = (lightBackground.to('oklch').coords[0] ?? 0) < 0.5 ? 'only dark' : 'only light';
    const cssDeps = [normalizePath(stylesheetPath), ...(preprocessed.deps?.values().map(normalizePath) ?? [])];
    const signature = `${lightBackgroundHex}|${darkBackgroundHex}|${lightFillHex}|${darkFillHex}`;
    return { lightFill, darkFill, lightFillHex, darkFillHex, lightBackgroundHex, darkBackgroundHex, singleScheme, signature, cssDeps };
});

// --- [ASSETS]

const headTag = (tag: string, attrs: NonNullable<HtmlTagDescriptor['attrs']>): HtmlTagDescriptor => ({ tag, attrs, injectTo: 'head' });
const resolveBase = (base: string): string => (base.endsWith('/') ? base : `${base}/`);
const manifestSizes = <A extends { readonly sizes: unknown }>(manifest: SiteAssetsOptions['manifest'], asset: A) => (manifest === undefined ? { ...asset, sizes: [] } : asset);
const buildSiteAssets = Effect.fnUntraced(function* (resolved: ResolvedConfig, options: SiteAssetsOptions) {
    const { icon } = options;
    const failed = HostingError.of({ _tag: 'SiteAssetFailed' }, icon);
    const [{ lightFill, darkFill, lightFillHex, darkFillHex, lightBackgroundHex, darkBackgroundHex, singleScheme, signature, cssDeps }, { Icon }, { Renderer }, { Theme }, { instructions }, { generateManifestIconsEntry }, { minimal2023Preset }] = yield* Effect.all(
        [
            resolveThemeColors(resolved, options),
            loadModule(() => import('@rasm/iconography/icon'), failed),
            loadModule(() => import('@rasm/iconography/renderer'), failed),
            loadModule(() => import('@rasm/iconography/theme'), failed),
            loadModule(() => import('@vite-pwa/assets-generator/api/instructions'), failed),
            loadModule(() => import('@vite-pwa/assets-generator/api/generate-manifest-icons-entry'), failed),
            loadModule(() => import('@vite-pwa/assets-generator/presets/minimal-2023'), failed),
        ],
        { concurrency: 'unbounded' },
    );
    const iconPath = resolve(resolved.root, icon);
    const { dir: iconDir, name: iconStem, base: svgFileName } = parsePath(iconPath);
    const [renderer, iconFamily] = yield* Effect.all([Renderer, Icon.fromDirectory(iconDir, iconStem)]).pipe(Effect.mapError(failed));
    const lightTheme = Theme.make({ color: lightFill });
    const lightSvg = yield* renderer.svg(iconFamily, { theme: lightTheme }).pipe(Effect.mapError(failed));
    const adaptiveSvg = lightFillHex === darkFillHex ? undefined : yield* renderer.adaptiveSvg(iconFamily, { light: lightTheme, dark: Theme.make({ color: darkFill }) }).pipe(Effect.mapError(failed));
    const base = resolveBase(resolved.base);
    const resizeOptions = { background: lightBackgroundHex, fit: 'contain' as const };
    const generated = yield* Effect.tryPromise({
        try: () =>
            instructions({
                imageResolver: Function.constant(Buffer.from(lightSvg)),
                imageName: svgFileName,
                preset: {
                    transparent: { ...manifestSizes(options.manifest, minimal2023Preset.transparent), padding: 0 },
                    maskable: { ...manifestSizes(options.manifest, minimal2023Preset.maskable), resizeOptions },
                    apple: { ...minimal2023Preset.apple, padding: 0, resizeOptions },
                },
                faviconPreset: '2023',
                htmlLinks: { xhtml: false, includeId: false },
                basePath: base,
                resolveSvgName: Function.identity,
            }),
        catch: failed,
    });
    const iconEntries = { ...generated.favicon, ...generated.apple, ...generated.transparent, ...generated.maskable };
    const iconAssets = yield* Effect.all(
        Record.map(iconEntries, (asset) =>
            adaptiveSvg !== undefined && asset.name === svgFileName
                ? Effect.succeed({ name: asset.name, mimeType: asset.mimeType, source: Buffer.from(adaptiveSvg) })
                : Effect.tryPromise({ try: asset.buffer, catch: HostingError.of({ _tag: 'SiteAssetFailed' }, asset.name) }).pipe(Effect.map((source) => ({ name: asset.name, mimeType: asset.mimeType, source }))),
        ),
        { concurrency: 'unbounded' },
    );
    const links = Array.filterMap(Record.values({ ...generated.favicon, ...generated.apple }), ({ linkObject }) => (linkObject === undefined ? Result.failVoid : Result.succeed(headTag('link', Struct.omit(linkObject, ['id'])))));
    const themeMetaTags =
        lightBackgroundHex === darkBackgroundHex
            ? [headTag('meta', { name: 'theme-color', content: lightBackgroundHex }), headTag('meta', { name: 'color-scheme', content: singleScheme })]
            : [headTag('meta', { name: 'theme-color', content: lightBackgroundHex, media: '(prefers-color-scheme: light)' }), headTag('meta', { name: 'theme-color', content: darkBackgroundHex, media: '(prefers-color-scheme: dark)' }), headTag('meta', { name: 'color-scheme', content: 'light dark' })];
    const watched = new Set<string>([...cssDeps, normalizePath(iconPath), ...Array.getSomes(iconFamily.masters.map(Struct.get('sourcePath'))).map(normalizePath)]);
    if (options.manifest === undefined) {
        return { assets: iconAssets, tags: [...links, ...themeMetaTags], watched, signature };
    }
    const href = `${base}${WEB_MANIFEST}`;
    const manifestJson = yield* Effect.orDie(
        Schema.encodeEffect(WebManifest)({
            short_name: options.manifest.name,
            display: 'standalone',
            start_url: base,
            theme_color: lightBackgroundHex,
            background_color: lightBackgroundHex,
            ...options.manifest,
            ...generateManifestIconsEntry('object', generated),
        }),
    );
    return {
        assets: { ...iconAssets, [href]: { name: WEB_MANIFEST, mimeType: 'application/manifest+json', source: Buffer.from(manifestJson) } },
        tags: [...links, headTag('link', { rel: 'manifest', href }), ...themeMetaTags],
        watched,
        signature,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const siteAssets = (options: SiteAssetsOptions): Plugin => {
    const { icon } = options;
    const { name: iconStem, ext: iconExt } = parsePath(icon);
    const iconSiblingPattern = new RegExp(globalThis.String.raw`^${RegExp.escape(iconStem)}(?:-\d+)?${RegExp.escape(iconExt)}$`, 'u');
    const runtimeFailed = HostingError.of({ _tag: 'SiteAssetFailed' }, icon);
    const runtimeLayer = Layer.unwrap(
        Effect.all([loadModule(() => import('@rasm/iconography/renderer'), runtimeFailed), loadModule(() => import('@effect/platform-node/NodeFileSystem'), runtimeFailed), loadModule(() => import('@effect/platform-node/NodePath'), runtimeFailed)], { concurrency: 'unbounded' }).pipe(
            Effect.map(([{ Renderer }, { layer: fsLayer }, { layer: pathLayer }]) => Layer.provideMerge(Renderer.layer, Layer.merge(fsLayer, pathLayer))),
        ),
    );
    const state: {
        config?: ResolvedConfig;
        runtime?: ManagedRuntime.ManagedRuntime<Layer.Success<typeof runtimeLayer>, Layer.Error<typeof runtimeLayer>> | undefined;
        signature?: string;
        watched: ReadonlySet<string>;
        watcher?: { add: (paths: readonly string[]) => void };
        registeredWatched: ReadonlySet<string>;
    } = {
        watched: new Set(),
        registeredWatched: new Set(),
    };
    const getRuntime = () => {
        state.runtime ??= ManagedRuntime.make(runtimeLayer);
        return state.runtime;
    };
    const disposeRuntime = () => {
        const current = state.runtime;
        state.runtime = undefined;
        return current === undefined ? Promise.resolve() : current.dispose();
    };
    const registerWatched = (files: ReadonlySet<string>) => {
        state.watched = state.watched.union(files);
        if (state.watcher !== undefined) {
            const unseen = [...files.difference(state.registeredWatched)];
            if (unseen.length > 0) {
                state.registeredWatched = state.registeredWatched.union(files);
                state.watcher.add(unseen);
            }
        }
    };
    const [built, invalidate] = Effect.runSync(
        Effect.suspend(() => (state.config === undefined ? HostingError.of({ _tag: 'SiteAssetFailed' }, icon)() : buildSiteAssets(state.config, options))).pipe(
            Effect.tap(({ watched, signature }) =>
                Effect.sync(() => {
                    state.signature = signature;
                    registerWatched(watched);
                }),
            ),
            Effect.cachedInvalidateWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        ),
    );
    const isIconSibling = (root: string, normalizedFile: string): boolean => posix.dirname(normalizedFile) === posix.dirname(normalizePath(resolve(root, icon))) && iconSiblingPattern.test(posix.basename(normalizedFile));
    const baseWatched = (root: string): readonly string[] => [normalizePath(resolve(root, icon)), normalizePath(resolve(root, options.stylesheet))];
    const isWatched = (root: string, normalizedFile: string): boolean => state.watched.has(normalizedFile) || baseWatched(root).includes(normalizedFile) || isIconSibling(root, normalizedFile);
    return {
        name: '@rasm/web-hosting/vite/site-assets',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        configResolved: (resolved) => {
            state.config = resolved;
            Effect.runSync(invalidate);
        },
        buildStart() {
            for (const file of new Set(baseWatched(this.environment.config.root)).union(state.watched)) {
                this.addWatchFile(file);
            }
        },
        watchChange(id) {
            const normalized = normalizePath(id);
            const { root, command } = this.environment.config;
            if (isWatched(root, normalized) && (command === 'build' || isIconSibling(root, normalized))) {
                Effect.runSync(invalidate);
            }
        },
        configureServer: ({ config: resolved, middlewares, watcher }) =>
            Effect.gen(function* () {
                const [{ defaultAssetName, toResolvedSize }, { minimal2023Preset }] = yield* Effect.all([loadModule(() => import('@vite-pwa/assets-generator'), runtimeFailed), loadModule(() => import('@vite-pwa/assets-generator/presets/minimal-2023'), runtimeFailed)], {
                    concurrency: 'unbounded',
                });
                const prefix = resolveBase(resolved.base);
                const presetKinds = ['apple', ...(options.manifest === undefined ? [] : (['transparent', 'maskable'] as const))] as const;
                const paths = new Set([`${prefix}favicon.ico`, `${prefix}${basename(icon)}`, ...(options.manifest === undefined ? [] : [`${prefix}${WEB_MANIFEST}`]), ...presetKinds.flatMap((kind) => minimal2023Preset[kind].sizes.map((size) => `${prefix}${defaultAssetName(kind, toResolvedSize(size))}`))]);
                state.watcher = watcher;
                const initial = baseWatched(resolved.root);
                state.registeredWatched = state.registeredWatched.union(new Set(initial));
                watcher.add(initial);
                middlewares.use((request, response, next) => {
                    if ((request.method !== 'GET' && request.method !== 'HEAD') || request.url === undefined) {
                        next();
                        return;
                    }
                    const [pathname] = String.split(request.url, '?');
                    if (!paths.has(pathname)) {
                        next();
                        return;
                    }
                    const fiber = getRuntime().runFork(
                        Effect.gen(function* () {
                            const exit = yield* Effect.exit(built);
                            const asset = Exit.isSuccess(exit) ? Option.getOrUndefined(Record.get(exit.value.assets, pathname)) : undefined;
                            if (response.writableEnded || response.destroyed) {
                                return;
                            }
                            if (asset === undefined) {
                                next(Exit.isFailure(exit) ? Cause.squash(exit.cause) : undefined);
                                return;
                            }
                            response
                                .setHeader('Content-Type', asset.mimeType)
                                .setHeader('Content-Length', asset.source.byteLength)
                                .setHeader('Cache-Control', 'no-cache')
                                .end(request.method === 'HEAD' ? undefined : asset.source);
                        }),
                    );
                    response.once('close', () => {
                        if (!response.writableEnded) {
                            fiber.interruptUnsafe();
                        }
                    });
                });
            }).pipe(Effect.runPromise),
        hotUpdate({ file, modules }) {
            const normalized = normalizePath(file);
            const { root } = this.environment.config;
            if (!isWatched(root, normalized)) {
                return modules;
            }
            if (isIconSibling(root, normalized)) {
                Effect.runSync(invalidate);
                this.environment.hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                return [];
            }
            const previousSignature = state.signature;
            const { config, hot } = this.environment;
            return getRuntime().runPromise(
                Effect.gen(function* () {
                    const resolved = Option.getOrUndefined(yield* Effect.option(resolveThemeColors(config, options)));
                    if (resolved === undefined) {
                        return modules;
                    }
                    registerWatched(new Set(resolved.cssDeps));
                    if (previousSignature !== undefined && resolved.signature === previousSignature) {
                        return modules;
                    }
                    state.signature = resolved.signature;
                    yield* invalidate;
                    if (previousSignature === undefined) {
                        return modules;
                    }
                    hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                    return [];
                }),
            );
        },
        generateBundle() {
            return getRuntime().runPromise(
                Effect.tap(built, ({ assets, watched }) =>
                    Effect.sync(() => {
                        for (const file of watched) {
                            this.addWatchFile(file);
                        }
                        for (const { name, source } of Record.values(assets)) {
                            this.emitFile({ type: 'asset', fileName: name, source });
                        }
                    }),
                ).pipe(Effect.asVoid),
            );
        },
        transformIndexHtml: () => getRuntime().runPromise(Effect.map(built, Struct.get('tags'))),
        closeBundle() {
            return !this.meta.watchMode && this.environment.config.command === 'build' ? disposeRuntime() : Promise.resolve();
        },
        closeWatcher: disposeRuntime,
        closeServer: disposeRuntime,
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { siteAssets };
