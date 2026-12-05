import { Buffer } from 'node:buffer';
import { basename, dirname, extname, parse as parsePath, resolve } from 'node:path';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { Palette } from '@rasm/iconography/rendering/palette';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Icon } from '@rasm/iconography/source/icon';
import { generateManifestIconsEntry } from '@vite-pwa/assets-generator/api/generate-manifest-icons-entry';
import { instructions } from '@vite-pwa/assets-generator/api/instructions';
import { minimal2023Preset } from '@vite-pwa/assets-generator/presets/minimal-2023';
import { formatRgb, oklch, rgb } from 'culori';
import { Array, Cause, Duration, Effect, Exit, Fiber, FiberSet, FileSystem, Function, Layer, ManagedRuntime, Option, Record, Result, Schema, Scope, String, Struct } from 'effect';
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
interface PropertyCandidate {
    readonly scheme: typeof Scheme.Type;
    readonly name: string;
    readonly value: string;
    readonly important: boolean;
    readonly layerRank: number;
    readonly specificity: number;
    readonly order: number;
}
interface GeneratedAsset {
    readonly name: string;
    readonly mimeType: string;
    readonly source: Buffer;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_ICON = 'icons/mark.svg';
const WEB_MANIFEST = 'manifest.webmanifest';
const UNLAYERED_RANK = Number.MAX_SAFE_INTEGER;
const MAX_RESOLUTION_PASSES = 16;
const DECODER = new TextDecoder();

// --- [MODELS] --------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark']);
const WebManifest = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const headTag = (tag: string, attrs: NonNullable<HtmlTagDescriptor['attrs']>): HtmlTagDescriptor => ({ tag, attrs, injectTo: 'head' });
const normalizeBase = (base: string): string => {
    const trimmed = base === './' || base === '.' ? '/' : base;
    const withLeading = trimmed.startsWith('/') ? trimmed : `/${trimmed}`;
    return withLeading.endsWith('/') ? withLeading : `${withLeading}/`;
};
const manifestSizes = <A extends { readonly sizes: unknown }>(manifest: SiteAssetsOptions['manifest'], asset: A) => (manifest === undefined ? { ...asset, sizes: [] } : asset);
const rootSelectorSpecificity = (selector: Selector): number | undefined => {
    if (selector.length === 1) {
        const [only] = selector;
        if (only?.type === 'type' && String.toLowerCase(only.name) === 'html') {
            return 1;
        }
        if (only?.type === 'pseudo-class' && (only.kind === 'root' || only.kind === 'host')) {
            return 10;
        }
    }
    if (selector.length === 2) {
        const [first, second] = selector;
        if (first?.type === 'type' && String.toLowerCase(first.name) === 'html' && second?.type === 'pseudo-class' && second.kind === 'root') {
            return 11;
        }
    }
    return undefined;
};
const invertScheme = (scheme: typeof Scheme.Type | 'none' | 'conflict'): typeof Scheme.Type | 'none' => {
    if (scheme === 'light') {
        return 'dark';
    }
    return scheme === 'dark' ? 'light' : 'none';
};
const extractColorSchemeCondition = (condition: MediaCondition): typeof Scheme.Type | 'none' | 'conflict' => {
    if (condition.type === 'feature') {
        const feature = condition.value;
        if (feature.type === 'plain' && feature.name === 'prefers-color-scheme' && feature.value.type === 'ident') {
            const ident = String.toLowerCase(feature.value.value);
            return Schema.is(Scheme)(ident) ? ident : 'none';
        }
        return 'none';
    }
    if (condition.type === 'not') {
        return invertScheme(extractColorSchemeCondition(condition.value));
    }
    if (condition.type === 'operation' && condition.operator === 'and') {
        let found: typeof Scheme.Type | 'none' = 'none';
        for (const sub of condition.conditions) {
            const next = extractColorSchemeCondition(sub);
            if (next === 'conflict') {
                return 'conflict';
            }
            if (next !== 'none') {
                if (found !== 'none' && found !== next) {
                    return 'conflict';
                }
                found = next;
            }
        }
        return found;
    }
    return 'none';
};
const mediaQueryScheme = (queries: readonly MediaQuery[]): typeof Scheme.Type | 'none' | 'conflict' => {
    if (queries.length !== 1) {
        return 'none';
    }
    const [query] = queries;
    if (query === undefined) {
        return 'none';
    }
    if (query.condition === null || query.condition === undefined) {
        return 'none';
    }
    const scheme = extractColorSchemeCondition(query.condition);
    return query.qualifier === 'not' ? invertScheme(scheme) : scheme;
};
const rawTokenText = (tokens: readonly TokenOrValue[]): string => {
    const out = DECODER.decode(
        transformStyleAttribute({
            code: Buffer.from('--x: 0'),
            visitor: {
                Declaration: {
                    custom: (decl) => ({ property: 'custom', value: { ...decl, value: [...tokens] } }),
                },
            },
        }).code,
    );
    return out.replace(/^--x:\s*/u, '').trim();
};
const serializeColor = (color: CssColor): string =>
    DECODER.decode(
        transformStyleAttribute({
            code: Buffer.from('color: transparent'),
            visitor: {
                Declaration: {
                    color: () => ({ property: 'color', value: color }),
                },
            },
        }).code,
    )
        .replace(/^color:\s*/u, '')
        .trim();
const initialPropertyText = (initial: ParsedComponent): string | undefined => {
    if (initial.type === 'token-list') {
        return rawTokenText(initial.value);
    }
    if (initial.type === 'color') {
        return serializeColor(initial.value);
    }
    return undefined;
};
const extractRootCustomProperties = (stylesheet: StyleSheet): Readonly<Record<typeof Scheme.Type, ReadonlyMap<string, string>>> => {
    const layerOrder = new Map<string, number>();
    const registerLayer = (name: string): number => {
        const existing = layerOrder.get(name);
        if (existing !== undefined) {
            return existing;
        }
        const rank = layerOrder.size;
        layerOrder.set(name, rank);
        return rank;
    };
    const candidates: PropertyCandidate[] = [];
    let order = 0;
    const nextOrder = () => {
        order += 1;
        return order;
    };
    const recordDeclarations = (declarations: readonly Declaration[], schemeScope: typeof Scheme.Type | undefined, important: boolean, layerRank: number, specificity: number) => {
        for (const decl of declarations) {
            if (decl.property === 'custom' && decl.value.name.startsWith('--')) {
                const value = rawTokenText(decl.value.value);
                const schemes = schemeScope === undefined ? Scheme.literals : [schemeScope];
                for (const scheme of schemes) {
                    candidates.push({ scheme, name: decl.value.name, value, important, layerRank, specificity, order: nextOrder() });
                }
            }
        }
    };
    const recordPropertyRule = (rule: Extract<Rule, { readonly type: 'property' }>) => {
        if (rule.value.initialValue === undefined || rule.value.initialValue === null || !rule.value.name.startsWith('--')) {
            return;
        }
        const value = initialPropertyText(rule.value.initialValue);
        if (value !== undefined) {
            for (const scheme of Scheme.literals) {
                candidates.push({ scheme, name: rule.value.name, value, important: false, layerRank: -1, specificity: 0, order: nextOrder() });
            }
        }
    };
    const recordStyleRule = (rule: Extract<Rule, { readonly type: 'style' }>, schemeScope: typeof Scheme.Type | undefined, currentLayer: string | undefined) => {
        const specs = Array.filterMap(rule.value.selectors, (selector) => {
            const spec = rootSelectorSpecificity(selector);
            return spec === undefined ? Result.failVoid : Result.succeed(spec);
        });
        if (specs.length === 0) {
            return;
        }
        const maxSpec = Math.max(...specs);
        const rank = currentLayer === undefined ? UNLAYERED_RANK : registerLayer(currentLayer);
        recordDeclarations(rule.value.declarations?.declarations ?? [], schemeScope, false, rank, maxSpec);
        recordDeclarations(rule.value.declarations?.importantDeclarations ?? [], schemeScope, true, rank, maxSpec);
    };
    const walkRule = (rule: Rule, schemeScope: typeof Scheme.Type | undefined, currentLayer: string | undefined) => {
        if (rule.type === 'layer-statement') {
            for (const nameParts of rule.value.names) {
                const full = currentLayer === undefined ? nameParts.join('.') : `${currentLayer}.${nameParts.join('.')}`;
                registerLayer(full);
            }
        } else if (rule.type === 'layer-block') {
            const name = rule.value.name === null || rule.value.name === undefined ? `__anon_${layerOrder.size}` : rule.value.name.join('.');
            const full = currentLayer === undefined ? name : `${currentLayer}.${name}`;
            registerLayer(full);
            walk(rule.value.rules, schemeScope, full);
        } else if (rule.type === 'media') {
            const detected = mediaQueryScheme(rule.value.query.mediaQueries);
            if (detected === 'conflict' || (detected !== 'none' && schemeScope !== undefined && schemeScope !== detected)) {
                return;
            }
            const nextScope = detected === 'none' ? schemeScope : detected;
            walk(rule.value.rules, nextScope, currentLayer);
        } else if (rule.type === 'supports') {
            walk(rule.value.rules, schemeScope, currentLayer);
        } else if (rule.type === 'property') {
            recordPropertyRule(rule);
        } else if (rule.type === 'style') {
            recordStyleRule(rule, schemeScope, currentLayer);
        }
    };
    const walk = (rules: readonly Rule[], schemeScope: typeof Scheme.Type | undefined, currentLayer: string | undefined) => {
        for (const rule of rules) {
            walkRule(rule, schemeScope, currentLayer);
        }
    };
    walk(stylesheet.rules, undefined, undefined);
    const compareCascade = (a: PropertyCandidate, b: PropertyCandidate): number => {
        if (a.important !== b.important) {
            return a.important ? 1 : -1;
        }
        if (a.layerRank !== b.layerRank) {
            return a.important ? b.layerRank - a.layerRank : a.layerRank - b.layerRank;
        }
        if (a.specificity !== b.specificity) {
            return a.specificity - b.specificity;
        }
        return a.order - b.order;
    };
    const buildMap = (scheme: typeof Scheme.Type) => {
        const sorted = candidates.filter((entry) => entry.scheme === scheme).toSorted(compareCascade);
        const map = new Map<string, string>();
        for (const { name, value } of sorted) {
            map.set(name, value);
        }
        return map;
    };
    return { light: buildMap('light'), dark: buildMap('dark') };
};
const evaluateToken = (declared: ReadonlyMap<string, string>, scheme: typeof Scheme.Type, token: string): Option.Option<string> => {
    let current = `var(${token})`;
    for (let pass = 0; pass < MAX_RESOLUTION_PASSES; pass += 1) {
        const state = { changed: false };
        const result = transformStyleAttribute({
            code: Buffer.from(`color: ${current}`),
            visitor: {
                Variable: (variable) => {
                    const raw = declared.get(variable.name.ident);
                    if (raw !== undefined) {
                        state.changed = true;
                        return { raw };
                    }
                    if (variable.fallback !== undefined && variable.fallback !== null) {
                        state.changed = true;
                        return variable.fallback;
                    }
                    return { type: 'var', value: variable };
                },
                Color: (color) => {
                    if (typeof color !== 'string' && color.type === 'light-dark') {
                        state.changed = true;
                        return scheme === 'dark' ? color.dark : color.light;
                    }
                    return color;
                },
            },
        });
        current = DECODER.decode(result.code)
            .replace(/^color:\s*/u, '')
            .trim();
        if (!state.changed) {
            break;
        }
    }
    return current.includes('var(') || current.includes('light-dark(') ? Option.none() : Option.some(current);
};
const readThemeColor = (declared: Readonly<Record<typeof Scheme.Type, ReadonlyMap<string, string>>>, stylesheet: string, scheme: typeof Scheme.Type, token: string) =>
    Effect.fromOption(Option.flatMapNullishOr(evaluateToken(declared[scheme], scheme, token), rgb), () => HostingError.of({ _tag: 'SiteAssetFailed' }, `${stylesheet} holds no ${scheme} color at ${token}`)());
const discoverIconDrawings = Effect.fnUntraced(function* (root: string, icon: string) {
    const fs = yield* FileSystem.FileSystem;
    const primary = resolve(root, icon);
    const { dir, name, ext } = parsePath(primary);
    const entries = yield* fs.readDirectory(dir).pipe(Effect.orElseSucceed(Array.empty<string>));
    const siblings = entries.filter((entry) => extname(entry) === ext && entry.startsWith(`${name}-`)).map((entry) => resolve(dir, entry));
    return [primary, ...siblings] as const;
});
const formatAssetSize = (size: number | { readonly width: number; readonly height: number }): string => (typeof size === 'number' ? `${size}x${size}` : `${size.width}x${size.height}`);
const knownAssetPaths = (base: string, icon: string, manifest: SiteAssetsOptions['manifest']): ReadonlySet<string> => {
    const prefix = normalizeBase(base);
    const paths = new Set<string>([`${prefix}favicon.ico`, `${prefix}${basename(icon)}`, `${prefix}apple-touch-icon-180x180.png`]);
    if (manifest !== undefined) {
        paths.add(`${prefix}${WEB_MANIFEST}`);
        for (const size of minimal2023Preset.transparent.sizes) {
            paths.add(`${prefix}pwa-${formatAssetSize(size)}.png`);
        }
        for (const size of minimal2023Preset.maskable.sizes) {
            paths.add(`${prefix}maskable-icon-${formatAssetSize(size)}.png`);
        }
    }
    return paths;
};
const buildSiteAssets = Effect.fnUntraced(function* (resolved: ResolvedConfig, { stylesheet, fill, background, icon = DEFAULT_ICON, manifest }: SiteAssetsOptions) {
    const fs = yield* FileSystem.FileSystem;
    const stylesheetPath = resolve(resolved.root, stylesheet);
    const rawCss = yield* fs.readFileString(stylesheetPath).pipe(Effect.mapError(HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet)));
    const preprocessed = yield* Effect.tryPromise({
        try: () => preprocessCSS(rawCss, stylesheetPath, resolved),
        catch: HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet),
    });
    const captured: { sheet?: StyleSheet } = {};
    yield* Effect.try({
        try: () =>
            transform({
                filename: stylesheetPath,
                code: Buffer.from(preprocessed.code),
                include: Features.Nesting,
                visitor: {
                    StyleSheet: (sheet) => {
                        captured.sheet = sheet;
                    },
                },
            }),
        catch: HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet),
    });
    const sheet = yield* Effect.fromOption(Option.fromUndefinedOr(captured.sheet), () => HostingError.of({ _tag: 'SiteAssetFailed' }, stylesheet)());
    const declared = extractRootCustomProperties(sheet);
    const [iconColor, light, dark] = yield* Effect.all([readThemeColor(declared, stylesheet, 'light', fill), readThemeColor(declared, stylesheet, 'light', background), readThemeColor(declared, stylesheet, 'dark', background)]);
    const chrome = formatRgb(light);
    const darkChrome = formatRgb(dark);
    const drawings = yield* discoverIconDrawings(resolved.root, icon);
    const painted = yield* Effect.all([Renderer, Icon.fromFiles(...drawings), Schema.decodeEffect(Palette)({ color: iconColor })]).pipe(
        Effect.flatMap(([renderer, loaded, palette]) => renderer.svg(loaded, { palette })),
        Effect.mapError(HostingError.of({ _tag: 'SiteAssetFailed' }, icon)),
    );
    const base = normalizeBase(resolved.base);
    const resizeOptions = { background: chrome, fit: 'contain' as const };
    const generated = yield* Effect.tryPromise({
        try: () =>
            instructions({
                imageResolver: Function.constant(Buffer.from(painted)),
                imageName: basename(icon),
                preset: {
                    transparent: { ...manifestSizes(manifest, minimal2023Preset.transparent), padding: 0 },
                    maskable: { ...manifestSizes(manifest, minimal2023Preset.maskable), resizeOptions },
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
    const icons = yield* Effect.all(
        Record.map(iconEntries, (asset) => Effect.tryPromise({ try: asset.buffer, catch: HostingError.of({ _tag: 'SiteAssetFailed' }, asset.name) }).pipe(Effect.map((source): GeneratedAsset => ({ name: asset.name, mimeType: asset.mimeType, source })))),
        { concurrency: 'unbounded' },
    );
    const links = Array.filterMap(Object.values({ ...generated.favicon, ...generated.apple }), ({ linkObject }) => (linkObject === undefined ? Result.failVoid : Result.succeed(headTag('link', Struct.omit(linkObject, ['id'])))));
    const singleScheme = oklch(light).l < 0.5 ? 'only dark' : 'only light';
    const themed =
        chrome === darkChrome
            ? [headTag('meta', { name: 'theme-color', content: chrome }), headTag('meta', { name: 'color-scheme', content: singleScheme })]
            : [headTag('meta', { name: 'theme-color', content: chrome, media: '(prefers-color-scheme: light)' }), headTag('meta', { name: 'theme-color', content: darkChrome, media: '(prefers-color-scheme: dark)' }), headTag('meta', { name: 'color-scheme', content: 'light dark' })];
    const watchedDeps = new Set<string>([normalizePath(stylesheetPath), ...drawings.map(normalizePath), ...[...(preprocessed.deps ?? [])].map(normalizePath)]);
    const signature = `${chrome}|${darkChrome}|${formatRgb(iconColor)}`;
    if (manifest === undefined) {
        return { assets: icons, tags: [...links, ...themed], watched: watchedDeps, signature };
    }
    const href = `${base}${WEB_MANIFEST}`;
    const serialized = yield* Effect.orDie(
        Schema.encodeEffect(WebManifest)({
            short_name: manifest.name,
            display: 'standalone',
            start_url: base,
            theme_color: chrome,
            background_color: chrome,
            ...manifest,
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
    const icon = options.icon ?? DEFAULT_ICON;
    const runtime = ManagedRuntime.make(Layer.provideMerge(Renderer.layer, nodeServices));
    const state: { config?: ResolvedConfig; signature?: string; watched: ReadonlySet<string> } = { watched: new Set() };
    const [built, invalidate] = runtime.runSync(
        Effect.suspend(() => (state.config === undefined ? HostingError.of({ _tag: 'SiteAssetFailed' }, 'Vite config not resolved')() : buildSiteAssets(state.config, options))).pipe(
            Effect.tap(({ watched, signature }) =>
                Effect.sync(() => {
                    state.watched = watched;
                    state.signature = signature;
                }),
            ),
            Effect.cachedInvalidateWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        ),
    );
    const baseWatched = (root: string): readonly string[] => [normalizePath(resolve(root, icon)), normalizePath(resolve(root, options.stylesheet))];
    const isWatched = (root: string, file: string): boolean => {
        const normalized = normalizePath(file);
        return state.watched.has(normalized) || baseWatched(root).includes(normalized) || dirname(normalized) === normalizePath(dirname(resolve(root, icon)));
    };
    return {
        name: '@rasm/web-hosting/vite/site-assets',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        configResolved: (resolved) => {
            state.config = resolved;
            runtime.runSync(invalidate);
        },
        buildStart(this: Rolldown.PluginContext) {
            for (const file of new Set([...baseWatched(this.environment.config.root), ...state.watched])) {
                this.addWatchFile(file);
            }
        },
        watchChange(this: Rolldown.PluginContext, id) {
            if (isWatched(this.environment.config.root, id)) {
                runtime.runSync(invalidate);
            }
        },
        configureServer: ({ config: resolved, middlewares, watcher, httpServer }) => {
            const paths = knownAssetPaths(resolved.base, icon, options.manifest);
            watcher.add([...baseWatched(resolved.root)]);
            const serverScope = runtime.runSync(Scope.make());
            const fibers = runtime.runSync(FiberSet.make<unknown, never>().pipe(Scope.provide(serverScope)));
            httpServer?.once('close', () => {
                runtime
                    .runPromise(Scope.close(serverScope, Exit.void))
                    .then(() => runtime.dispose())
                    .catch(Function.constVoid);
            });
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
                    FiberSet.run(
                        fibers,
                        Effect.matchCause(
                            Effect.map(built, ({ assets, watched }) => {
                                watcher.add([...watched]);
                                return Record.get(assets, pathname);
                            }),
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
                    ),
                );
                request.on('close', () => {
                    if (!response.writableEnded) {
                        runtime.runFork(Fiber.interrupt(fiber));
                    }
                });
            });
        },
        hotUpdate(this: { readonly environment: DevEnvironment }, { file, modules }) {
            if (!isWatched(this.environment.config.root, file)) {
                return modules;
            }
            const previousSignature = state.signature;
            runtime.runSync(invalidate);
            const iconPath = normalizePath(resolve(this.environment.config.root, icon));
            if (file === iconPath || dirname(file) === dirname(iconPath)) {
                this.environment.hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                return [];
            }
            return runtime.runPromise(
                Effect.match(built, {
                    onFailure: () => modules,
                    onSuccess: ({ signature }) => {
                        if (previousSignature !== undefined && signature !== previousSignature) {
                            this.environment.hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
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
                    for (const { name, source } of Object.values(assets)) {
                        this.emitFile({ type: 'asset', fileName: name, source });
                    }
                }),
            );
        },
        transformIndexHtml: () => runtime.runPromise(Effect.map(built, Struct.get('tags'))),
        closeBundle: () => (state.config?.command === 'build' ? runtime.dispose() : undefined),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { siteAssets };
