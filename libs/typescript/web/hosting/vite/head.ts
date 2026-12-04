import { Buffer } from 'node:buffer';
import { basename, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { paint } from '@rasm/icons';
import { generateManifestIconsEntry } from '@vite-pwa/assets-generator/api/generate-manifest-icons-entry';
import { instructions } from '@vite-pwa/assets-generator/api/instructions';
import { minimal2023Preset } from '@vite-pwa/assets-generator/presets/minimal-2023';
import { formatRgb, oklch, rgb } from 'culori';
import { Array, Cause, Deferred, Duration, Effect, Exit, FileSystem, Function, Option, Record, Result, Schema, Struct } from 'effect';
import { type ChildNode, list, parse } from 'postcss';
import { type Connect, type DevEnvironment, type HtmlTagDescriptor, normalizePath, type Plugin, type ResolvedConfig, type Rolldown } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Scheme = 'light' | 'dark';

interface HeadOptions {
    readonly stylesheet: string;
    readonly fill: string;
    readonly background: string;
    readonly icon?: string;
    readonly manifest?: Omit<WebAppManifest, 'icons'> & { readonly name: string };
}
interface HeadAsset {
    readonly name: string;
    readonly mimeType: string;
    readonly source: Buffer;
}
interface HeadOutput {
    readonly assets: Record.ReadonlyRecord<string, HeadAsset>;
    readonly tags: readonly HtmlTagDescriptor[];
}
interface SchemeMaps {
    readonly light: Map<string, string>;
    readonly dark: Map<string, string>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CSS_CALL = /^(?<call>var|light-dark)\((?<parameters>.*)\)$/isu;
const DOCUMENT_ROOT = /^(?::root|:host|html)$/iu;
const MEDIA_SCHEME = /^(?:(?:all|screen)and)?\(prefers-color-scheme:(?<scheme>light|dark)\)$/iu;
const DEFAULT_ICON = 'icons/mark.svg';
const WEB_MANIFEST = 'manifest.webmanifest';

// --- [MODELS] --------------------------------------------------------------------------

const WebManifest = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const headTag = (tag: string, attrs: NonNullable<HtmlTagDescriptor['attrs']>): HtmlTagDescriptor => ({ tag, attrs, injectTo: 'head' });
const watchPaths = (root: string, icon: string, stylesheet: string) => [resolve(root, icon), resolve(root, stylesheet)].map(normalizePath);
const collectDeclarations = (nodes: readonly ChildNode[], maps: SchemeMaps, scope?: Scheme): void => {
    for (const node of nodes) {
        if (node.type === 'decl' && node.prop.startsWith('--')) {
            if (scope !== 'dark') {
                maps.light.set(node.prop, node.value);
            }
            if (scope !== 'light') {
                maps.dark.set(node.prop, node.value);
            }
        } else if (node.type === 'rule' && node.selectors.some((selector) => DOCUMENT_ROOT.test(selector))) {
            collectDeclarations(node.nodes, maps, scope);
        } else if (node.type === 'atrule' && node.nodes !== undefined) {
            const name = node.name.toLowerCase();
            if (name === 'layer') {
                collectDeclarations(node.nodes, maps, scope);
            } else if (name === 'media') {
                const matched = MEDIA_SCHEME.exec(node.params.replaceAll(/\s/gu, ''))?.groups?.['scheme']?.toLowerCase();
                if (matched === 'light' && scope !== 'dark') {
                    collectDeclarations(node.nodes, maps, 'light');
                } else if (matched === 'dark' && scope !== 'light') {
                    collectDeclarations(node.nodes, maps, 'dark');
                }
            }
        }
    }
};
const resolveColor = (declared: ReadonlyMap<string, string>, scheme: Scheme, value: string, seen: ReadonlySet<string> = new Set()): Option.Option<string> => {
    const token = value.trim();
    const { call, parameters } = CSS_CALL.exec(token)?.groups ?? {};
    if (call === undefined || parameters === undefined) {
        return Option.some(token);
    }
    const args = list.comma(parameters);
    if (call.toLowerCase() === 'var') {
        const [name, fallback] = args;
        const resolved = name === undefined || seen.has(name) ? Option.none<string>() : Option.flatMap(Option.fromUndefinedOr(declared.get(name)), (next) => resolveColor(declared, scheme, next, new Set([...seen, name])));
        if (Option.isSome(resolved)) {
            return resolved;
        }
        return fallback === undefined ? Option.none() : resolveColor(declared, scheme, fallback, seen);
    }
    if (args.length !== 2) {
        return Option.none();
    }
    const branch = scheme === 'dark' ? args[1] : args[0];
    return branch === undefined ? Option.none() : resolveColor(declared, scheme, branch, seen);
};
const manifestSizes = <A extends { readonly sizes: unknown }>(manifest: HeadOptions['manifest'], asset: A) => (manifest === undefined ? { ...asset, sizes: [] } : asset);
const renderAsset = (iconPath: string, asset: { readonly name: string; readonly mimeType: string; readonly buffer: () => Promise<Buffer> }) =>
    Effect.tryPromise({ try: asset.buffer, catch: (cause) => new Cause.UnknownError(cause, `icon ${asset.name} of ${iconPath}`) }).pipe(Effect.map((source): HeadAsset => ({ name: asset.name, mimeType: asset.mimeType, source })));
const readThemeColor = (maps: SchemeMaps, stylesheet: string, scheme: Scheme, token: string) => Effect.fromOption(Option.flatMapNullishOr(resolveColor(maps[scheme], scheme, `var(${token})`), rgb)).pipe(Effect.mapError(() => new Cause.NoSuchElementError(`${stylesheet} holds no ${scheme} color at ${token}`)));
const buildHeadAssets = Effect.fnUntraced(function* ({ root, base }: ResolvedConfig, { stylesheet, fill, background, icon = DEFAULT_ICON, manifest }: HeadOptions) {
    const fs = yield* FileSystem.FileSystem;
    const css = yield* fs.readFileString(resolve(root, stylesheet));
    const { nodes } = yield* Effect.try({ try: () => parse(css, { from: stylesheet }), catch: (cause) => new Cause.UnknownError(cause, `stylesheet ${stylesheet}`) });
    const maps: SchemeMaps = { light: new Map(), dark: new Map() };
    collectDeclarations(nodes, maps);
    const [iconColor, light, dark] = yield* Effect.all([readThemeColor(maps, stylesheet, 'light', fill), readThemeColor(maps, stylesheet, 'light', background), readThemeColor(maps, stylesheet, 'dark', background)]);
    const chrome = formatRgb(light);
    const darkChrome = formatRgb(dark);
    const painted = yield* paint([resolve(root, icon)], { color: iconColor });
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
        catch: (cause) => new Cause.UnknownError(cause, `icon instructions of ${icon}`),
    });
    const iconEntries = { ...generated.favicon, ...generated.apple, ...generated.transparent, ...generated.maskable };
    const icons = yield* Effect.all(
        Record.map(iconEntries, (asset) => renderAsset(icon, asset)),
        { concurrency: 'unbounded' },
    );
    const links = Array.filterMap(Object.values({ ...generated.favicon, ...generated.apple }), ({ linkObject }) => (linkObject === undefined ? Result.failVoid : Result.succeed(headTag('link', Struct.omit(linkObject, ['id'])))));
    const singleScheme = oklch(light).l < 0.5 ? 'only dark' : 'only light';
    const themed =
        chrome === darkChrome
            ? [headTag('meta', { name: 'theme-color', content: chrome }), headTag('meta', { name: 'color-scheme', content: singleScheme })]
            : [headTag('meta', { name: 'theme-color', content: chrome, media: '(prefers-color-scheme: light)' }), headTag('meta', { name: 'theme-color', content: darkChrome, media: '(prefers-color-scheme: dark)' }), headTag('meta', { name: 'color-scheme', content: 'light dark' })];
    if (manifest === undefined) {
        return { assets: icons, tags: [...links, ...themed] };
    }
    const href = `${base}${WEB_MANIFEST}`;
    const serialized = yield* Effect.orDie(Schema.encodeEffect(WebManifest)({ short_name: manifest.name, display: 'standalone', start_url: base, theme_color: chrome, background_color: chrome, ...manifest, ...generateManifestIconsEntry('object', generated) }));
    const manifestAsset: HeadAsset = { name: WEB_MANIFEST, mimeType: 'application/manifest+json', source: Buffer.from(serialized) };
    return { assets: { ...icons, [href]: manifestAsset }, tags: [...links, headTag('link', { rel: 'manifest', href }), ...themed] };
}, Effect.provide(layer));
const serveDevAsset =
    <E>(built: Effect.Effect<HeadOutput, E>): Connect.NextHandleFunction =>
    (request, response, next) => {
        if ((request.method !== 'GET' && request.method !== 'HEAD') || request.url === undefined) {
            next();
            return;
        }
        const [pathname] = request.url.split('?', 1);
        if (pathname === undefined) {
            next();
            return;
        }
        const headOnly = request.method === 'HEAD';
        const served = Effect.map(built, ({ assets }) => Record.get(assets, pathname));
        Effect.runFork(
            Effect.matchCause(served, {
                onFailure: (cause) => next(Cause.squash(cause)),
                onSuccess: Option.match({
                    onNone: () => next(),
                    onSome: ({ mimeType, source }) =>
                        response
                            .setHeader('Content-Type', mimeType)
                            .setHeader('Cache-Control', 'no-cache')
                            .end(headOnly ? undefined : source),
                }),
            }),
        );
    };
const emitHeadAssets = Effect.fnUntraced(function* <E>(context: Rolldown.PluginContext, built: Effect.Effect<HeadOutput, E>) {
    const { assets } = yield* built;
    for (const { name, source } of Object.values(assets)) {
        context.emitFile({ type: 'asset', fileName: name, source });
    }
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const head = (options: HeadOptions): Plugin => {
    const icon = options.icon ?? DEFAULT_ICON;
    const config = Deferred.makeUnsafe<ResolvedConfig>();
    const [built, invalidate] = Deferred.await(config).pipe(
        Effect.flatMap((resolved) => buildHeadAssets(resolved, options)),
        Effect.cachedInvalidateWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
        Effect.runSync,
    );
    return {
        name: '@rasm/web-hosting/vite/head',
        applyToEnvironment: ({ config: { consumer } }) => consumer === 'client',
        configResolved: (resolved) => {
            Deferred.doneUnsafe(config, Effect.succeed(resolved));
        },
        buildStart(this: Rolldown.PluginContext) {
            const { root } = this.environment.config;
            for (const file of watchPaths(root, icon, options.stylesheet)) {
                this.addWatchFile(file);
            }
        },
        watchChange(this: Rolldown.PluginContext, id) {
            if (watchPaths(this.environment.config.root, icon, options.stylesheet).includes(normalizePath(id))) {
                Effect.runSync(invalidate);
            }
        },
        configureServer: ({ config: resolved, middlewares, watcher }) => {
            watcher.add(watchPaths(resolved.root, icon, options.stylesheet));
            middlewares.use(serveDevAsset(built));
        },
        hotUpdate(this: { readonly environment: DevEnvironment }, { file, modules }) {
            const [iconPath, stylesheetPath] = watchPaths(this.environment.config.root, icon, options.stylesheet);
            if (file !== iconPath && file !== stylesheetPath) {
                return modules;
            }
            Effect.runSync(invalidate);
            if (file === iconPath) {
                this.environment.hot.send({ type: 'full-reload', path: '*', triggeredBy: file });
                return [];
            }
            return modules;
        },
        generateBundle(this: Rolldown.PluginContext) {
            return Effect.runPromise(emitHeadAssets(this, built));
        },
        transformIndexHtml: () => Effect.runPromise(Effect.map(built, Struct.get('tags'))),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { head };
