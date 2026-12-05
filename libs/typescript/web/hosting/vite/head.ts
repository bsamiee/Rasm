import { Buffer } from 'node:buffer';
import { basename, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Palette } from '@rasm/iconography/rendering/palette';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Master } from '@rasm/iconography/source/master';
import { generateManifestIconsEntry } from '@vite-pwa/assets-generator/api/generate-manifest-icons-entry';
import { instructions } from '@vite-pwa/assets-generator/api/instructions';
import { minimal2023Preset } from '@vite-pwa/assets-generator/presets/minimal-2023';
import { formatRgb, oklch, rgb } from 'culori';
import { Array, Cause, Deferred, Duration, Effect, Exit, FileSystem, Filter, Function, Layer, Match, Option, Record, Result, Schema, String, Struct } from 'effect';
import { type ChildNode, list, parse } from 'postcss';
import { type DevEnvironment, type HtmlTagDescriptor, normalizePath, type Plugin, type ResolvedConfig, type Rolldown } from 'vite';
import type { WebAppManifest } from 'web-app-manifest';

// --- [TYPES] ---------------------------------------------------------------------------

interface HeadOptions {
    readonly stylesheet: string;
    readonly fill: string;
    readonly background: string;
    readonly icon?: string;
    readonly manifest?: Omit<WebAppManifest, 'icons'> & { readonly name: string };
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CSS_CALL = /^(?<call>var|light-dark)\((?<parameters>.*)\)$/isu;
const DOCUMENT_ROOT = /^(?::root|:host|html)$/iu;
const MEDIA_SCHEME = /^(?:(?:all|screen)and)?\(prefers-color-scheme:(?<scheme>light|dark)\)$/iu;
const DEFAULT_ICON = 'icons/mark.svg';
const WEB_MANIFEST = 'manifest.webmanifest';

// --- [MODELS] --------------------------------------------------------------------------

const Scheme = Schema.Literals(['light', 'dark']);
const WebManifest = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const headTag = (tag: string, attrs: NonNullable<HtmlTagDescriptor['attrs']>): HtmlTagDescriptor => ({ tag, attrs, injectTo: 'head' });
const mediaAtRule = Filter.make((node: ChildNode) => {
    if (node.type !== 'atrule' || node.nodes === undefined || String.toLowerCase(node.name) !== 'media') {
        return Result.failVoid;
    }
    const matched = MEDIA_SCHEME.exec(node.params.replaceAll(/\s/gu, ''))?.groups?.['scheme']?.toLowerCase();
    return Schema.is(Scheme)(matched) ? Result.succeed({ nodes: node.nodes, scheme: matched }) : Result.failVoid;
});
const collectDeclarations = (nodes: readonly ChildNode[], scope?: typeof Scheme.Type): readonly (readonly [typeof Scheme.Type, string, string])[] =>
    nodes.flatMap(
        Match.type<ChildNode>().pipe(
            Match.withReturnType<readonly (readonly [typeof Scheme.Type, string, string])[]>(),
            Match.when({ type: 'decl', prop: String.startsWith('--') }, ({ prop, value }) => (scope === undefined ? Scheme.literals : [scope]).map((target) => [target, prop, value] as const)),
            Match.when({ type: 'rule', selectors: (selectors) => selectors.some((selector) => DOCUMENT_ROOT.test(selector)) }, ({ nodes: children }) => collectDeclarations(children, scope)),
            Match.when({ type: 'atrule', name: (name) => String.toLowerCase(name) === 'layer' }, ({ nodes: children }) => (children === undefined ? [] : collectDeclarations(children, scope))),
            Match.whenFilter(mediaAtRule, ({ nodes: children, scheme }) => (scope === undefined || scope === scheme ? collectDeclarations(children, scheme) : [])),
            Match.orElse(() => []),
        ),
    );
const resolveColor = (declared: ReadonlyMap<string, string>, scheme: typeof Scheme.Type, value: string, seen: ReadonlySet<string> = new Set()): Option.Option<string> => {
    const token = value.trim();
    const { call, parameters } = CSS_CALL.exec(token)?.groups ?? {};
    if (call === undefined || parameters === undefined) {
        return Option.some(token);
    }
    const args = list.comma(parameters);
    if (call.toLowerCase() === 'var') {
        const [name, fallback] = args;
        return Option.fromUndefinedOr(name).pipe(
            Option.filter((key) => !seen.has(key)),
            Option.flatMap((key) => Option.flatMap(Option.fromUndefinedOr(declared.get(key)), (next) => resolveColor(declared, scheme, next, new Set([...seen, key])))),
            Option.orElse(() => Option.flatMap(Option.fromUndefinedOr(fallback), (next) => resolveColor(declared, scheme, next, seen))),
        );
    }
    return Option.fromUndefinedOr(args.length === 2 ? args[scheme === 'dark' ? 1 : 0] : undefined).pipe(Option.flatMap((branch) => resolveColor(declared, scheme, branch, seen)));
};
const manifestSizes = <A extends { readonly sizes: unknown }>(manifest: HeadOptions['manifest'], asset: A) => (manifest === undefined ? { ...asset, sizes: [] } : asset);
const readThemeColor = (declared: Readonly<Record<typeof Scheme.Type, ReadonlyMap<string, string>>>, stylesheet: string, scheme: typeof Scheme.Type, token: string) =>
    Effect.fromOption(Option.flatMapNullishOr(resolveColor(declared[scheme], scheme, `var(${token})`), rgb), () => new Cause.NoSuchElementError(`${stylesheet} holds no ${scheme} color at ${token}`));
const buildHeadAssets = Effect.fnUntraced(
    function* ({ root, base }: ResolvedConfig, { stylesheet, fill, background, icon = DEFAULT_ICON, manifest }: HeadOptions) {
        const fs = yield* FileSystem.FileSystem;
        const css = yield* fs.readFileString(resolve(root, stylesheet));
        const { nodes } = yield* Effect.try({ try: () => parse(css, { from: stylesheet }), catch: (cause) => new Cause.UnknownError(cause, `stylesheet ${stylesheet}`) });
        const [lightEntries, darkEntries] = Array.partition(collectDeclarations(nodes), ([scheme, prop, value]) => (scheme === 'light' ? Result.succeed([prop, value] as const) : Result.fail([prop, value] as const)));
        const declared = { light: new Map(lightEntries), dark: new Map(darkEntries) } as const;
        const [iconColor, light, dark] = yield* Effect.all([readThemeColor(declared, stylesheet, 'light', fill), readThemeColor(declared, stylesheet, 'light', background), readThemeColor(declared, stylesheet, 'dark', background)]);
        const chrome = formatRgb(light);
        const darkChrome = formatRgb(dark);
        const [renderer, master, palette] = yield* Effect.all([Renderer, Master.fromFile(resolve(root, icon)), Schema.decodeEffect(Palette)({ color: iconColor })]);
        const painted = yield* renderer.svg(master, { palette });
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
            Record.map(iconEntries, (asset) => Effect.tryPromise({ try: asset.buffer, catch: (cause) => new Cause.UnknownError(cause, `icon ${asset.name} of ${icon}`) }).pipe(Effect.map((source) => ({ name: asset.name, mimeType: asset.mimeType, source })))),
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
        return { assets: { ...icons, [href]: { name: WEB_MANIFEST, mimeType: 'application/manifest+json', source: Buffer.from(serialized) } }, tags: [...links, headTag('link', { rel: 'manifest', href }), ...themed] };
    },
    Effect.provide(Layer.provideMerge(Renderer.layer, layer)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const head = (options: HeadOptions): Plugin => {
    const icon = options.icon ?? DEFAULT_ICON;
    const watched = (root: string): readonly [string, string] => [normalizePath(resolve(root, icon)), normalizePath(resolve(root, options.stylesheet))];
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
            for (const file of watched(this.environment.config.root)) {
                this.addWatchFile(file);
            }
        },
        watchChange(this: Rolldown.PluginContext, id) {
            if (watched(this.environment.config.root).includes(normalizePath(id))) {
                Effect.runSync(invalidate);
            }
        },
        configureServer: ({ config: resolved, middlewares, watcher }) => {
            watcher.add(watched(resolved.root));
            middlewares.use((request, response, next) => {
                if ((request.method !== 'GET' && request.method !== 'HEAD') || request.url === undefined) {
                    next();
                    return;
                }
                const [pathname] = String.split(request.url, '?');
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
            });
        },
        hotUpdate(this: { readonly environment: DevEnvironment }, { file, modules }) {
            const [iconPath, stylesheetPath] = watched(this.environment.config.root);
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
            return Effect.runPromise(
                Effect.map(built, ({ assets }) => {
                    for (const { name, source } of Object.values(assets)) {
                        this.emitFile({ type: 'asset', fileName: name, source });
                    }
                }),
            );
        },
        transformIndexHtml: () => Effect.runPromise(Effect.map(built, Struct.get('tags'))),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { head };
