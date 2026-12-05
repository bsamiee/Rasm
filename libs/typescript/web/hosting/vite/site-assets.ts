import { Buffer } from 'node:buffer';
import { basename, dirname, parse as parsePath, resolve } from 'node:path';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { Icon } from '@rasm/iconography/icon';
import { Palette } from '@rasm/iconography/palette';
import { Renderer } from '@rasm/iconography/renderer';
import { generateManifestIconsEntry } from '@vite-pwa/assets-generator/api/generate-manifest-icons-entry';
import { instructions } from '@vite-pwa/assets-generator/api/instructions';
import { type AssetSize, defaultAssetName, minimal2023Preset } from '@vite-pwa/assets-generator/config';
import { formatRgb, oklch, rgb } from 'culori';
import { Array, Cause, Deferred, Duration, Effect, Exit, FileSystem, Function, Layer, ManagedRuntime, Match, Option, Order, Record, Result, Schema, String, Struct } from 'effect';
import { type CssColor, type Declaration, Features, type MediaCondition, type MediaQuery, type ParsedComponent, type Rule, type Selector, type StyleSheet, type TokenOrValue, transform, transformStyleAttribute } from 'lightningcss';
import { type DevEnvironment, type HtmlTagDescriptor, normalizePath, type Plugin, preprocessCSS, type ResolvedConfig, type Rolldown } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';
import { HostingError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface SiteAssetsOptions {
    readonly stylesheet: string;
    readonly fill: string;
    readonly background: string;
    readonly icon?: string;
    readonly manifest?: Omit<WebAppManifest, 'icons'> & { readonly name: string };
}
interface LayerNode {
    readonly index: number;
    readonly children: Map<string, LayerNode>;
}
type MediaVerdict = typeof Scheme.Type | 'all' | 'skip';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WEB_MANIFEST = 'manifest.webmanifest';
const DECODER = new TextDecoder();

// --- [MODELS] --------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark']);
const WebManifest = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CSS]

const sanitizeColor = (color: CssColor): CssColor => {
    if (typeof color === 'string') {
        return color;
    }
    if (color.type === 'light-dark') {
        return { type: 'light-dark', light: sanitizeColor(color.light), dark: sanitizeColor(color.dark) };
    }
    return color;
};
const sanitizeTokens = (tokens: readonly TokenOrValue[]): readonly TokenOrValue[] =>
    tokens.map((token): TokenOrValue => {
        if (token.type === 'var') {
            return {
                type: 'var',
                value: {
                    name: token.value.name.from === null || token.value.name.from === undefined ? { ident: token.value.name.ident } : { ident: token.value.name.ident, from: token.value.name.from },
                    ...(token.value.fallback === null || token.value.fallback === undefined ? {} : { fallback: [...sanitizeTokens(token.value.fallback)] }),
                },
            };
        }
        if (token.type === 'function') {
            return { type: 'function', value: { name: token.value.name, arguments: [...sanitizeTokens(token.value.arguments)] } };
        }
        if (token.type === 'color') {
            return { type: 'color', value: sanitizeColor(token.value) };
        }
        return token;
    });
const rootSelectorSpecificity = (selector: Selector): Option.Option<number> => {
    if (selector.length === 1) {
        const [only] = selector;
        if (only?.type === 'type' && String.toLowerCase(only.name) === 'html') {
            return Option.some(1);
        }
        if (only?.type === 'pseudo-class' && (only.kind === 'root' || only.kind === 'host')) {
            return Option.some(10);
        }
        return Option.none();
    }
    if (selector.length === 2) {
        const [first, second] = selector;
        if (first?.type === 'type' && String.toLowerCase(first.name) === 'html' && second?.type === 'pseudo-class' && second.kind === 'root') {
            return Option.some(11);
        }
    }
    return Option.none();
};
const invertVerdict = (verdict: MediaVerdict): MediaVerdict => {
    if (verdict === 'light') {
        return 'dark';
    }
    return verdict === 'dark' ? 'light' : 'skip';
};
const extractColorSchemeCondition = (condition: MediaCondition): MediaVerdict =>
    Match.value(condition).pipe(
        Match.when({ type: 'feature' }, ({ value: feature }) => {
            if (feature.type === 'plain' && feature.name === 'prefers-color-scheme' && feature.value.type === 'ident') {
                const ident = String.toLowerCase(feature.value.value);
                return Schema.is(Scheme)(ident) ? ident : 'skip';
            }
            return 'skip';
        }),
        Match.when({ type: 'not' }, ({ value }) => invertVerdict(extractColorSchemeCondition(value))),
        Match.when({ type: 'operation', operator: 'and' }, ({ conditions }) =>
            conditions.reduce<MediaVerdict>((acc, sub) => {
                if (acc === 'skip') {
                    return 'skip';
                }
                const next = extractColorSchemeCondition(sub);
                if (next === 'skip') {
                    return 'skip';
                }
                if (acc === 'all') {
                    return next;
                }
                if (next === 'all' || next === acc) {
                    return acc;
                }
                return 'skip';
            }, 'all'),
        ),
        Match.orElse(() => 'skip' as const),
    );
const mediaQueryVerdict = (queries: readonly MediaQuery[]): MediaVerdict => {
    if (queries.length !== 1) {
        return 'skip';
    }
    const [query] = queries;
    if (query === undefined) {
        return 'skip';
    }
    const mediaType = String.toLowerCase(query.mediaType);
    if (mediaType !== 'all' && mediaType !== 'screen') {
        return 'skip';
    }
    if (query.condition === null || query.condition === undefined) {
        return query.qualifier === 'not' ? 'skip' : 'all';
    }
    const verdict = extractColorSchemeCondition(query.condition);
    return query.qualifier === 'not' ? invertVerdict(verdict) : verdict;
};
const initialPropertyTokens = (initial: ParsedComponent): Option.Option<readonly TokenOrValue[]> => {
    if (initial.type === 'token-list') {
        return Option.some(sanitizeTokens(initial.value));
    }
    if (initial.type === 'color') {
        return Option.some([{ type: 'color', value: sanitizeColor(initial.value) }]);
    }
    return Option.none();
};
const compareNumberPaths = Order.Array(Order.Number);
const compareCascade = Order.combineAll<{
    readonly important: boolean;
    readonly layerPath: readonly number[];
    readonly specificity: number;
    readonly order: number;
}>([Order.mapInput(Order.Boolean, ({ important }) => important), (a, b) => (a.important ? compareNumberPaths(b.layerPath, a.layerPath) : compareNumberPaths(a.layerPath, b.layerPath)), Order.mapInput(Order.Number, ({ specificity }) => specificity), Order.mapInput(Order.Number, ({ order }) => order)]);
const extractRootCustomProperties = (stylesheet: StyleSheet): Readonly<Record<typeof Scheme.Type, ReadonlyMap<string, readonly TokenOrValue[]>>> => {
    const rootLayer: LayerNode = { index: 0, children: new Map() };
    const counters = { anon: 0, order: 0 };
    const registerLayerPath = (segments: readonly string[]): readonly number[] => {
        let node = rootLayer;
        const path: number[] = [];
        for (const segment of segments) {
            let child = node.children.get(segment);
            if (child === undefined) {
                child = { index: node.children.size, children: new Map() };
                node.children.set(segment, child);
            }
            path.push(child.index);
            node = child;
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
    const nextOrder = () => {
        counters.order += 1;
        return counters.order;
    };
    const recordDeclarations = (declarations: readonly Declaration[], schemeScope: typeof Scheme.Type | undefined, important: boolean, layerPath: readonly number[], specificity: number) => {
        for (const decl of declarations) {
            if (decl.property === 'custom' && decl.value.name.startsWith('--')) {
                const tokens = sanitizeTokens(decl.value.value);
                for (const scheme of schemeScope === undefined ? Scheme.literals : [schemeScope]) {
                    candidates.push({ scheme, name: decl.value.name, tokens, important, layerPath, specificity, order: nextOrder() });
                }
            }
        }
    };
    const walkRule = (rule: Rule, schemeScope: typeof Scheme.Type | undefined, currentLayerSegments: readonly string[]) => {
        if (rule.type === 'layer-statement') {
            for (const nameParts of rule.value.names) {
                registerLayerPath([...currentLayerSegments, ...nameParts]);
            }
        } else if (rule.type === 'layer-block') {
            const parts = rule.value.name ?? [`__anon_${(counters.anon += 1)}`];
            const nextSegments = [...currentLayerSegments, ...parts];
            registerLayerPath(nextSegments);
            walk(rule.value.rules, schemeScope, nextSegments);
        } else if (rule.type === 'media') {
            const verdict = mediaQueryVerdict(rule.value.query.mediaQueries);
            if (verdict !== 'skip' && (verdict === 'all' || schemeScope === undefined || schemeScope === verdict)) {
                walk(rule.value.rules, verdict === 'all' ? schemeScope : verdict, currentLayerSegments);
            }
        } else if (rule.type === 'property') {
            const { name, initialValue } = rule.value;
            if (initialValue !== undefined && initialValue !== null && name.startsWith('--')) {
                const tokens = initialPropertyTokens(initialValue);
                if (Option.isSome(tokens)) {
                    for (const scheme of Scheme.literals) {
                        candidates.push({ scheme, name, tokens: tokens.value, important: false, layerPath: [-1], specificity: 0, order: nextOrder() });
                    }
                }
            }
        } else if (rule.type === 'style') {
            const { selectors, declarations } = rule.value;
            const specs = Array.filterMap(selectors, (selector) => Option.match(rootSelectorSpecificity(selector), { onNone: () => Result.failVoid, onSome: Result.succeed }));
            if (Array.isArrayNonEmpty(specs)) {
                const maxSpec = Array.max(specs, Order.Number);
                const layerPath = currentLayerSegments.length === 0 ? [Number.POSITIVE_INFINITY] : [...registerLayerPath(currentLayerSegments), Number.POSITIVE_INFINITY];
                recordDeclarations(declarations?.declarations ?? [], schemeScope, false, layerPath, maxSpec);
                recordDeclarations(declarations?.importantDeclarations ?? [], schemeScope, true, layerPath, maxSpec);
            }
        }
    };
    const walk = (rules: readonly Rule[], schemeScope: typeof Scheme.Type | undefined, currentLayerSegments: readonly string[]) => {
        for (const rule of rules) {
            walkRule(rule, schemeScope, currentLayerSegments);
        }
    };
    walk(stylesheet.rules, undefined, []);
    const buildMap = (scheme: typeof Scheme.Type) => {
        const sorted = candidates.filter((entry) => entry.scheme === scheme).toSorted(compareCascade);
        return new Map(sorted.map(({ name, tokens }) => [name, tokens] as const));
    };
    return { light: buildMap('light'), dark: buildMap('dark') };
};
const runTokenPass = (declared: ReadonlyMap<string, readonly TokenOrValue[]>, scheme: typeof Scheme.Type, current: string) => {
    const flags = { changed: false, unresolved: false };
    const result = transformStyleAttribute({
        code: Buffer.from(`color: ${current}`),
        visitor: {
            Variable: (variable) => {
                const stored = declared.get(variable.name.ident);
                if (stored !== undefined) {
                    flags.changed = true;
                    return [...stored];
                }
                if (variable.fallback !== undefined && variable.fallback !== null) {
                    flags.changed = true;
                    return [...sanitizeTokens(variable.fallback)];
                }
                flags.unresolved = true;
                return { type: 'var', value: { name: variable.name } };
            },
            Color: (color) => {
                if (typeof color !== 'string' && color.type === 'light-dark') {
                    flags.changed = true;
                    return sanitizeColor(scheme === 'dark' ? color.dark : color.light);
                }
                return sanitizeColor(color);
            },
        },
    });
    const next = DECODER.decode(result.code)
        .replace(/^color:\s*/u, '')
        .trim();
    return { next, ...flags };
};
const evaluateToken = (declared: ReadonlyMap<string, readonly TokenOrValue[]>, scheme: typeof Scheme.Type, token: string): Effect.Effect<Option.Option<string>, HostingError> =>
    Effect.try({
        try: () => {
            let current = `var(${token})`;
            let unresolved = false;
            for (let pass = 0; pass < 16; pass += 1) {
                const { next, changed, unresolved: stepUnresolved } = runTokenPass(declared, scheme, current);
                current = next;
                unresolved = stepUnresolved;
                if (!changed || unresolved) {
                    break;
                }
            }
            return unresolved || current.includes('var(') || current.includes('light-dark(') ? Option.none() : Option.some(current);
        },
        catch: HostingError.of({ _tag: 'SiteAssetFailed' }, `${scheme} ${token}`),
    });
const readThemeColor = (declared: Readonly<Record<typeof Scheme.Type, ReadonlyMap<string, readonly TokenOrValue[]>>>, stylesheet: string, scheme: typeof Scheme.Type, token: string) =>
    evaluateToken(declared[scheme], scheme, token).pipe(Effect.flatMap((resolved) => Effect.fromOption(Option.flatMapNullishOr(resolved, rgb), () => HostingError.of({ _tag: 'SiteAssetFailed' }, `${stylesheet} ${scheme} ${token}`)())));
const extractThemeTokens = Effect.fnUntraced(function* (resolved: ResolvedConfig, { stylesheet, fill, background }: Pick<SiteAssetsOptions, 'stylesheet' | 'fill' | 'background'>) {
    const fs = yield* FileSystem.FileSystem;
    const stylesheetPath = resolve(resolved.root, stylesheet);
    const rawCss = yield* fs.readFileString(stylesheetPath).pipe(Effect.mapError(HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet)));
    const preprocessed = yield* Effect.tryPromise({
        try: () => preprocessCSS(rawCss, stylesheetPath, resolved),
        catch: HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet),
    });
    const captured: { sheet?: StyleSheet } = {};
    yield* Effect.try({
        try: () => {
            const lowered = transform({
                filename: stylesheetPath,
                code: Buffer.from(preprocessed.code),
                include: Features.Nesting,
            }).code;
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
        catch: HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet),
    });
    const sheet = yield* Effect.fromOption(Option.fromUndefinedOr(captured.sheet), () => HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet)());
    const declared = extractRootCustomProperties(sheet);
    const [lightFill, darkFill, lightBackground, darkBackground] = yield* Effect.all([readThemeColor(declared, stylesheet, 'light', fill), readThemeColor(declared, stylesheet, 'dark', fill), readThemeColor(declared, stylesheet, 'light', background), readThemeColor(declared, stylesheet, 'dark', background)]);
    const cssDeps = [normalizePath(stylesheetPath), ...(preprocessed.deps?.values().map(normalizePath) ?? [])];
    const signature = `${formatRgb(lightBackground)}|${formatRgb(darkBackground)}|${formatRgb(lightFill)}|${formatRgb(darkFill)}`;
    return { lightFill, darkFill, lightBackground, darkBackground, signature, cssDeps };
});

// --- [ASSETS]

const headTag = (tag: string, attrs: NonNullable<HtmlTagDescriptor['attrs']>): HtmlTagDescriptor => ({ tag, attrs, injectTo: 'head' });
const resolveBase = (base: string): string => (base.endsWith('/') ? base : `${base}/`);
const manifestSizes = <A extends { readonly sizes: unknown }>(manifest: SiteAssetsOptions['manifest'], asset: A) => (manifest === undefined ? { ...asset, sizes: [] } : asset);
const toResolvedAssetSize = (size: AssetSize) => (typeof size === 'number' ? { width: size, height: size, original: size } : { width: size.width, height: size.height, original: size });
const knownAssetPaths = (base: string, icon: string, manifest: SiteAssetsOptions['manifest']): ReadonlySet<string> => {
    const prefix = resolveBase(base);
    const iconName = basename(icon);
    const paths = new Set<string>([`${prefix}favicon.ico`, ...(iconName.endsWith('.svg') ? [`${prefix}${iconName}`] : []), ...minimal2023Preset.apple.sizes.map((size) => `${prefix}${defaultAssetName('apple', toResolvedAssetSize(size))}`)]);
    if (manifest !== undefined) {
        paths.add(`${prefix}${WEB_MANIFEST}`);
        for (const size of minimal2023Preset.transparent.sizes) {
            paths.add(`${prefix}${defaultAssetName('transparent', toResolvedAssetSize(size))}`);
        }
        for (const size of minimal2023Preset.maskable.sizes) {
            paths.add(`${prefix}${defaultAssetName('maskable', toResolvedAssetSize(size))}`);
        }
    }
    return paths;
};
const buildSiteAssets = Effect.fnUntraced(function* (resolved: ResolvedConfig, options: SiteAssetsOptions, icon: string) {
    const { lightFill, darkFill, lightBackground, darkBackground, signature, cssDeps } = yield* extractThemeTokens(resolved, options);
    const chrome = formatRgb(lightBackground);
    const darkChrome = formatRgb(darkBackground);
    const primary = resolve(resolved.root, icon);
    const { dir: iconDir, name: iconStem } = parsePath(primary);
    const [renderer, loaded, lightPalette, darkPalette] = yield* Effect.all([Renderer, Icon.fromDirectory(iconDir, iconStem), Schema.decodeEffect(Palette)({ color: lightFill }), Schema.decodeEffect(Palette)({ color: darkFill })]).pipe(Effect.mapError(HostingError.of({ _tag: 'SiteAssetFailed' }, icon)));
    const painted = yield* renderer.svg(loaded, { palette: lightPalette }).pipe(Effect.mapError(HostingError.of({ _tag: 'SiteAssetFailed' }, icon)));
    const adaptiveSvg = yield* formatRgb(lightFill) === formatRgb(darkFill) ? Effect.undefined : renderer.adaptiveSvg(loaded, { light: lightPalette, dark: darkPalette }).pipe(Effect.mapError(HostingError.of({ _tag: 'SiteAssetFailed' }, icon)));
    const base = resolveBase(resolved.base);
    const resizeOptions = { background: chrome, fit: 'contain' as const };
    const generated = yield* Effect.tryPromise({
        try: () =>
            instructions({
                imageResolver: Function.constant(Buffer.from(painted)),
                imageName: basename(icon),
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
        catch: HostingError.of({ _tag: 'SiteAssetFailed' }, icon),
    });
    const iconEntries = { ...generated.favicon, ...generated.apple, ...generated.transparent, ...generated.maskable };
    const svgFileName = basename(icon);
    const icons = yield* Effect.all(
        Record.map(iconEntries, (asset) =>
            adaptiveSvg !== undefined && asset.name === svgFileName
                ? Effect.succeed({ name: asset.name, mimeType: asset.mimeType, source: Buffer.from(adaptiveSvg) })
                : Effect.tryPromise({ try: asset.buffer, catch: HostingError.of({ _tag: 'SiteAssetFailed' }, asset.name) }).pipe(Effect.map((source) => ({ name: asset.name, mimeType: asset.mimeType, source }))),
        ),
        { concurrency: 'unbounded' },
    );
    const links = Array.filterMap(Record.values({ ...generated.favicon, ...generated.apple }), ({ linkObject }) => (linkObject === undefined ? Result.failVoid : Result.succeed(headTag('link', Struct.omit(linkObject, ['id'])))));
    const singleScheme = oklch(lightBackground).l < 0.5 ? 'only dark' : 'only light';
    const themed =
        chrome === darkChrome
            ? [headTag('meta', { name: 'theme-color', content: chrome }), headTag('meta', { name: 'color-scheme', content: singleScheme })]
            : [headTag('meta', { name: 'theme-color', content: chrome, media: '(prefers-color-scheme: light)' }), headTag('meta', { name: 'theme-color', content: darkChrome, media: '(prefers-color-scheme: dark)' }), headTag('meta', { name: 'color-scheme', content: 'light dark' })];
    const fs = yield* FileSystem.FileSystem;
    const iconPattern = new RegExp(globalThis.String.raw`^${RegExp.escape(iconStem)}(?:-\d+)?\.svg$`, 'u');
    const iconEntriesInDir = yield* fs.readDirectory(iconDir).pipe(Effect.orElseSucceed(Array.empty<string>));
    const iconFiles = iconEntriesInDir.filter((entry) => iconPattern.test(entry)).map((entry) => normalizePath(resolve(iconDir, entry)));
    const watchedDeps = new Set<string>([...cssDeps, normalizePath(primary), ...iconFiles]);
    if (options.manifest === undefined) {
        return { assets: icons, tags: [...links, ...themed], watched: watchedDeps, signature };
    }
    const href = `${base}${WEB_MANIFEST}`;
    const serialized = yield* Effect.orDie(
        Schema.encodeEffect(WebManifest)({
            short_name: options.manifest.name,
            display: 'standalone',
            start_url: base,
            theme_color: chrome,
            background_color: chrome,
            ...options.manifest,
            ...generateManifestIconsEntry('object', generated),
        }),
    );
    return {
        assets: { ...icons, [href]: { name: WEB_MANIFEST, mimeType: 'application/manifest+json', source: Buffer.from(serialized) } },
        tags: [...links, headTag('link', { rel: 'manifest', href }), ...themed],
        watched: watchedDeps,
        signature,
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const siteAssets = (options: SiteAssetsOptions): Plugin => {
    const icon = options.icon ?? 'icons/mark.svg';
    const runtime = ManagedRuntime.make(Layer.provideMerge(Renderer.layer, nodeServices));
    const resolvedDeferred = Deferred.makeUnsafe<ResolvedConfig>();
    const state: { config?: ResolvedConfig; signature?: string; watched: ReadonlySet<string>; watcher?: { add: (paths: readonly string[]) => void }; registeredWatched: Set<string> } = {
        watched: new Set(),
        registeredWatched: new Set(),
    };
    const [built, invalidate] = Effect.runSync(
        resolvedDeferred.pipe(
            Deferred.await,
            Effect.flatMap((config) => buildSiteAssets(config, options, icon)),
            Effect.tap(({ watched, signature }) =>
                Effect.sync(() => {
                    state.watched = watched;
                    state.signature = signature;
                    if (state.watcher !== undefined) {
                        const unseen = [...watched].filter((file) => !state.registeredWatched.has(file));
                        if (unseen.length > 0) {
                            for (const file of unseen) {
                                state.registeredWatched.add(file);
                            }
                            state.watcher.add(unseen);
                        }
                    }
                }),
            ),
            Effect.cachedInvalidateWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        ),
    );
    const isIconSibling = (root: string, normalizedFile: string): boolean => {
        const primary = normalizePath(resolve(root, icon));
        const { dir, name, ext } = parsePath(primary);
        if (dirname(normalizedFile) !== dir) {
            return false;
        }
        return new RegExp(globalThis.String.raw`^${RegExp.escape(name)}(?:-\d+)?${RegExp.escape(ext)}$`, 'u').test(basename(normalizedFile));
    };
    const baseWatched = (root: string): readonly string[] => [normalizePath(resolve(root, icon)), normalizePath(resolve(root, options.stylesheet))];
    const isWatched = (root: string, file: string): boolean => {
        const normalized = normalizePath(file);
        return state.watched.has(normalized) || baseWatched(root).includes(normalized) || isIconSibling(root, normalized);
    };
    return {
        name: '@rasm/web-hosting/vite/site-assets',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        configResolved: (resolved) => {
            state.config = resolved;
            Deferred.doneUnsafe(resolvedDeferred, Effect.succeed(resolved));
            Effect.runSync(invalidate);
        },
        buildStart(this: Rolldown.PluginContext) {
            for (const file of new Set([...baseWatched(this.environment.config.root), ...state.watched])) {
                this.addWatchFile(file);
            }
        },
        watchChange(this: Rolldown.PluginContext, id) {
            if (isWatched(this.environment.config.root, id)) {
                Effect.runSync(invalidate);
            }
        },
        configureServer: ({ config: resolved, middlewares, watcher }) => {
            const paths = knownAssetPaths(resolved.base, icon, options.manifest);
            state.watcher = watcher;
            const initial = baseWatched(resolved.root);
            for (const file of initial) {
                state.registeredWatched.add(file);
            }
            watcher.add([...initial]);
            middlewares.use((request, response, pass) => {
                if ((request.method !== 'GET' && request.method !== 'HEAD') || request.url === undefined) {
                    pass();
                    return;
                }
                const [pathname] = String.split(request.url, '?');
                if (!paths.has(pathname)) {
                    pass();
                    return;
                }
                const headOnly = request.method === 'HEAD';
                const fiber = runtime.runFork(
                    Effect.matchCause(
                        Effect.map(built, ({ assets }) => Record.get(assets, pathname)),
                        {
                            onFailure: (cause) => {
                                if (!response.writableEnded && !response.destroyed) {
                                    pass(Cause.squash(cause));
                                }
                            },
                            onSuccess: Option.match({
                                onNone: () => {
                                    if (!response.writableEnded && !response.destroyed) {
                                        pass();
                                    }
                                },
                                onSome: ({ mimeType, source }) => {
                                    if (response.writableEnded || response.destroyed) {
                                        return;
                                    }
                                    response
                                        .setHeader('Content-Type', mimeType)
                                        .setHeader('Content-Length', source.byteLength)
                                        .setHeader('Cache-Control', 'no-cache')
                                        .end(headOnly ? undefined : source);
                                },
                            }),
                        },
                    ),
                );
                response.once('close', () => {
                    if (!response.writableEnded) {
                        fiber.interruptUnsafe();
                    }
                });
            });
        },
        hotUpdate(this: { readonly environment: DevEnvironment }, { file, modules }) {
            const normalized = normalizePath(file);
            const { root } = this.environment.config;
            if (!isWatched(root, normalized)) {
                return modules;
            }
            const previousSignature = state.signature;
            Effect.runSync(invalidate);
            if (isIconSibling(root, normalized)) {
                this.environment.hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                return [];
            }
            const resolved = state.config;
            if (resolved === undefined) {
                return modules;
            }
            return runtime.runPromise(
                Effect.match(extractThemeTokens(resolved, options), {
                    onFailure: () => modules,
                    onSuccess: ({ signature }) => {
                        if (previousSignature !== undefined && signature !== previousSignature) {
                            this.environment.hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                            return [];
                        }
                        return modules;
                    },
                }),
            );
        },
        generateBundle(this: Rolldown.PluginContext) {
            return runtime.runPromise(
                Effect.map(built, ({ assets, watched }) => {
                    for (const file of watched) {
                        this.addWatchFile(file);
                    }
                    for (const { name, source } of Record.values(assets)) {
                        this.emitFile({ type: 'asset', fileName: name, source });
                    }
                }),
            );
        },
        transformIndexHtml: () => runtime.runPromise(Effect.map(built, Struct.get('tags'))),
        closeBundle(this: Rolldown.PluginContext) {
            if (!this.meta.watchMode && state.config?.command === 'build') {
                return runtime.dispose();
            }
            return Promise.resolve();
        },
        closeWatcher: () => runtime.dispose(),
        closeServer: () => runtime.dispose(),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { siteAssets };
