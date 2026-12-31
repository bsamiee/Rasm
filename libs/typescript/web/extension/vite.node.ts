import { join, parse, posix, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import type { Frame } from '@rasm/iconography/rendering/frame';
import type { IconTheme } from '@rasm/iconography/rendering/theme';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { emitFiles } from '@rasm/vite/emit-files';
import { workspace } from '@rasm/vite/workspace';
import { Array, Effect, FileSystem, Formatter, Number, Option, Predicate, Record, Schema, SchemaGetter, Struct, UndefinedOr } from 'effect';
import { BuildEnvironment, build, createIdResolver, type HtmlTagDescriptor, normalizePath, type PluginOption, type ResolvedConfig, resolveConfig, type Rolldown, type UserConfig } from 'vite';
import { ExtensionError } from '#/errors';
import { ExtensionManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const LOCALES = '_locales';
const NO_ENTRY = 'data:text/javascript,';
const PACKAGE = 'package.json';
const STORE_ICON = { width: 128, padding: 1 / 8 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface IconOptions {
    readonly actionSize?: number;
    readonly file?: string;
    readonly frame?: typeof fitIcon;
    readonly theme?: typeof IconTheme.Input.Encoded;
}

const Path = Schema.NonEmptyString.pipe(Schema.decode({ decode: SchemaGetter.transform((path) => posix.normalize(path).replace(/^\/+/v, '')), encode: SchemaGetter.passthrough() }));

class BuildManifest extends ExtensionManifest.extend<BuildManifest>('BuildManifest')({
    icons: Schema.Record(Schema.String, Path).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
    default_locale: Schema.optionalKey(Schema.NonEmptyString),
    minimum_chrome_version: Schema.optionalKey(Schema.NonEmptyString),
    background: Schema.optionalKey(Schema.Struct({ service_worker: Path, type: Schema.Literal('module') })),
    action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(Path), default_icon: Schema.optionalKey(Schema.Union([Path, Schema.Record(Schema.String, Path)])) })),
    options_page: Schema.optionalKey(Path),
    options_ui: Schema.optionalKey(Schema.Struct({ page: Path })),
    side_panel: Schema.optionalKey(Schema.Struct({ default_path: Path })),
    devtools_page: Schema.optionalKey(Path),
    chrome_url_overrides: Schema.optionalKey(Schema.Record(Schema.String, Path)),
    mime_types_handler: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ handler_url: Path }))),
    sandbox: Schema.optionalKey(Schema.Struct({ pages: Schema.Array(Path) })),
    web_accessible_resources: Schema.Struct({ resources: Schema.Array(Path) }).pipe(Schema.Array, Schema.optionalKey),
    content_scripts: Schema.Struct({ js: Schema.optionalKey(Schema.Array(Path)), css: Schema.optionalKey(Schema.Array(Path)) }).pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))),
    storage: Schema.optionalKey(Schema.Struct({ managed_schema: Schema.optionalKey(Path) })),
    declarative_net_request: Schema.optionalKey(Schema.Struct({ rule_resources: Schema.Array(Schema.Struct({ path: Path })) })),
}) {
    static readonly #decode = Schema.decodeEffect(Schema.fromJsonString(BuildManifest));
    static readonly #inspect = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([BuildManifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Never) })])));
    static readonly #is = Schema.is(BuildManifest);
    static readonly #text = (root: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, ExtensionManifest.file)));

    static readonly inspect = (root: string) =>
        Effect.flatMap(BuildManifest.#text(root), BuildManifest.#inspect).pipe(
            Effect.map(Option.liftPredicate(BuildManifest.#is)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );

    static readonly read = (root: string) => Effect.flatMap(BuildManifest.#text(root), BuildManifest.#decode);

    get resources() {
        return listPaths(this.web_accessible_resources).filter((path) => !path.includes('*'));
    }

    get pages() {
        return listPaths([this.action?.default_popup, this.options_page, this.options_ui, this.side_panel, this.devtools_page, this.chrome_url_overrides, this.mime_types_handler, this.sandbox, this.resources.filter((path) => path.endsWith('.html'))]);
    }

    get chunks() {
        return [...Array.fromNullishOr(this.background?.service_worker).map(scriptEntry), ...this.pages.map((id) => ({ id, fileName: `${id}.js` }))];
    }

    sources({ root, publicDir }: Pick<ResolvedConfig, 'root' | 'publicDir'>) {
        const { pages } = this;
        const scripts = listPaths(this.content_scripts.map(Struct.get('js')));
        const emitted = new Set([...listPaths([this.icons, this.action?.default_icon, this.background?.service_worker]), ...scripts, ...pages]);
        const files = listPaths([this.content_scripts.map(Struct.get('css')), this.storage, this.declarative_net_request, this.resources]).filter((path) => !emitted.has(path));
        const sources = [...scripts.map((fileName) => ({ ...scriptEntry(fileName), bundle: compile })), ...files.map((id) => ({ id, fileName: id, bundle: undefined }))];
        return FileSystem.FileSystem.use((fs) =>
            Effect.all({
                assets: publicDir === '' ? Effect.succeed(sources) : Effect.filter(sources, ({ fileName }) => Effect.map(fs.exists(join(publicDir, fileName)), (isPublic) => !isPublic)),
                generated: Effect.filter(pages, (id) => Effect.map(fs.exists(join(root, id)), (exists) => !exists)).pipe(Effect.map((missing) => new Set(missing))),
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const extensionVite = Object.assign(
    ({ plugins = Array.empty, icon = {} }: { readonly plugins?: () => readonly PluginOption[]; readonly icon?: IconOptions | false } = {}): PluginOption[] => {
        const sharedPlugins = () => [buildDefaults(), workspace(), ...plugins()];
        const scripts = new Map<string, string>();
        return [
            ...sharedPlugins(),
            emitFiles({ files: (root) => Effect.map(BuildManifest.read(root), ({ default_locale }) => ({ include: [ExtensionManifest.file, ...Array.fromNullishOr(default_locale).flatMap((locale) => ['*', locale].map((folder) => posix.join(LOCALES, folder, 'messages.json')))] })) }),
            {
                name: '@rasm/web-extension/vite.node:injections',
                enforce: 'pre',
                sharedDuringBuild: true,
                resolveId: {
                    order: 'pre',
                    filter: { id: /\?(?:function|script)$/v },
                    handler(source, importer, options) {
                        return this.resolve(source, importer, { ...options, skipSelf: true }).then((resolution) => (resolution?.external === false ? `\0${resolution.id}` : resolution));
                    },
                },
                load: {
                    filter: { id: /^\0.*\?(?:function|script)$/v },
                    handler(id) {
                        return INJECTIONS[id.endsWith('?script') ? 'script' : 'function'](this, id.slice(1, id.indexOf('?')), sharedPlugins).pipe(
                            Effect.map((code) => ({ code, moduleType: 'js' as const })),
                            Effect.runPromise,
                        );
                    },
                },
            },
            {
                name: '@rasm/web-extension/vite.node',
                apply: 'build',
                sharedDuringBuild: true,
                config: ({ root = '.', build: buildOptions = {} }) =>
                    BuildManifest.read(resolve(root)).pipe(
                        Effect.map((manifest): UserConfig => ({
                            input: Predicate.isNotNullish(buildOptions.watch) ? [] : Record.fromIterableWith(manifest.chunks, ({ id, fileName }) => [fileName, normalizePath(resolve(root, id))]),
                            build: {
                                ...UndefinedOr.map(manifest.minimum_chrome_version, (version) => ({ target: `chrome${version}` })),
                                assetsInlineLimit: () => true,
                                modulePreload: { polyfill: false },
                                sourcemap: true,
                                ...Struct.pick(buildOptions, ['target', 'assetsInlineLimit', 'modulePreload', 'sourcemap']),
                                rolldownOptions: { output: { entryFileNames: '[name]' } },
                            },
                        })),
                        Effect.provide(layer),
                        Effect.runPromise,
                    ),
                buildStart() {
                    const { config } = this.environment;
                    const { root } = config;
                    return Effect.gen({ self: this }, function* () {
                        const manifest = yield* BuildManifest.read(root);
                        const artwork = icon === false || (manifest.action?.default_icon === undefined && Record.isEmptyReadonlyRecord(manifest.icons)) ? undefined : { file: 'icons/mark.svg', ...icon };
                        const watched = artwork === undefined ? [] : [posix.dirname(artwork.file), ...(artwork.theme === undefined ? [PACKAGE] : [])];
                        [ExtensionManifest.file, LOCALES, ...watched].forEach((path) => this.addWatchFile(join(root, path)));
                        const { assets, generated } = yield* manifest.sources(config);
                        scripts.clear();
                        generated.forEach((page) => {
                            const path = normalizePath(join(root, page));
                            this.addWatchFile(path);
                            scripts.set(path, `./${posix.parse(page).name}`);
                        });
                        const entries = manifest.chunks;
                        const chunks = Array.isArrayEmpty(entries) ? [{ id: NO_ENTRY }] : (this.meta.watchMode ? entries : []).map(({ id, fileName }) => ({ id: normalizePath(join(root, id)), fileName }));
                        chunks.forEach((chunk) => {
                            this.emitFile({ type: 'chunk', ...chunk });
                        });
                        const fs = yield* FileSystem.FileSystem;
                        const files = yield* Effect.forEach(
                            assets,
                            ({ id, fileName, bundle }) =>
                                Effect.gen({ self: this }, function* () {
                                    const path = join(root, id);
                                    const source =
                                        bundle === undefined
                                            ? yield* Effect.andThen(
                                                  Effect.sync(() => this.addWatchFile(path)),
                                                  fs.readFile(path),
                                              )
                                            : (yield* bundle(this, path, sharedPlugins)).code;
                                    return { type: 'asset', fileName, source } as const;
                                }),
                            { concurrency: 'unbounded' },
                        );
                        [...files, ...(artwork === undefined ? [] : yield* drawIcons(root, manifest, artwork))].forEach((asset) => {
                            this.emitFile(asset);
                        });
                    }).pipe(Effect.provide(layer), Effect.runPromise);
                },
                resolveId: { filter: { id: /\.html$/v }, handler: (source) => (scripts.has(source) ? source : null) },
                load: { filter: { id: /\.html$/v }, handler: (id) => (scripts.has(id) ? '<!doctype html>' : null) },
                transformIndexHtml: {
                    order: 'pre',
                    handler(_, { filename }): HtmlTagDescriptor[] {
                        const src = scripts.get(filename);
                        return src === undefined
                            ? []
                            : [
                                  { tag: 'meta', attrs: { charset: 'utf-8' } },
                                  { tag: 'script', attrs: { type: 'module', src } },
                              ];
                    },
                },
                generateBundle(_, bundle) {
                    Record.toEntries(bundle)
                        .filter(([, output]) => output.type === 'chunk' && output.facadeModuleId === NO_ENTRY)
                        .forEach(([fileName]) => {
                            Reflect.deleteProperty(bundle, fileName);
                        });
                },
            },
        ];
    },
    { entries: (root: string) => Effect.flatMap(BuildManifest.inspect(root), (manifestOption) => Effect.transposeOption(Option.map(manifestOption, (manifest) => findSources(root, manifest)))) },
);

const listPaths = (value: unknown): readonly string[] => Array.dedupe(Predicate.isString(value) ? [value] : Object.values(Predicate.isObjectOrArray(value) ? value : {}).flatMap(listPaths));
const withoutExtension = (path: string) => path.replace(/\.(?:html|js)$/v, '');
const scriptEntry = (fileName: string) => ({ id: withoutExtension(fileName), fileName });

const compile = (context: Rolldown.PluginContext, entry: string, plugins: () => PluginOption[], output: Pick<Rolldown.OutputOptions, 'name' | 'exports'> = {}) => {
    const { config } = context.environment;
    return Effect.promise(() =>
        build({
            ...Struct.pick(config, ['define', 'resolve']),
            root: config.root,
            mode: config.mode,
            configFile: false,
            logLevel: 'warn',
            plugins: plugins(),
            build: { ...Struct.pick(config.build, ['target', 'minify']), write: false, assetsInlineLimit: () => true, rolldownOptions: { input: entry, preserveEntrySignatures: output.name === undefined ? false : 'strict', output: { format: 'iife', codeSplitting: false, ...output } } },
        }),
    ).pipe(
        Effect.flatMap((outputs) => Effect.fromOption(Array.findFirst(Array.ensure(outputs), (result) => 'output' in result))),
        Effect.map(({ output: [chunk, ...others] }) => (Array.isReadonlyArrayEmpty(others) ? chunk : context.error(`${entry} built ${[chunk, ...others].map(Struct.get('fileName')).join(', ')}, where a script takes one output`))),
        Effect.tap(({ moduleIds }) => Effect.sync(() => moduleIds.filter((module) => !module.startsWith('\0')).forEach((module) => context.addWatchFile(module.replace(/\?.*/v, ''))))),
    );
};

const INJECTIONS = {
    function: (context: Rolldown.PluginContext, entry: string, plugins: () => PluginOption[]) =>
        Effect.map(compile(context, entry, plugins, { name: 'injected', exports: 'named' }), ({ code, exports }) => exports.map((name) => `${name === 'default' ? 'export default function' : `export const ${name} = function`} (...args) { ${code}; return injected.${name}(...args); }`).join('\n')),
    script: (context: Rolldown.PluginContext, entry: string, plugins: () => PluginOption[]) => Effect.map(compile(context, entry, plugins), ({ code }) => `export const path = ${Formatter.formatJson(context.getFileName(context.emitFile({ type: 'asset', name: `${parse(entry).name}.js`, source: code })))};`),
};

const decodeBrand = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.NonEmptyString }) })));
const decodeSizes = Schema.decodeEffect(Schema.Array(Schema.Tuple([Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), Schema.String])));

const fitIcon = (width: number, use: 'action' | 'store'): Frame => (use === 'store' && width === STORE_ICON.width ? { _tag: 'OpticalPad', ...STORE_ICON, snap: { minimumStemWidth: 1 } } : { _tag: 'Square', width, snap: { minimumStemWidth: 1 } });

const drawIcons = Effect.fnUntraced(function* (root: string, { icons, action }: BuildManifest, { file, theme, frame = fitIcon, actionSize = 512 }: IconOptions & { readonly file: string }) {
    const [{ IconFamily }, { Renderer }, { Resvg }, { IconTheme }] = yield* Effect.promise(() => Promise.all([import('@rasm/iconography/family'), import('@rasm/iconography/rendering/renderer'), import('@rasm/iconography/rendering/resvg.node'), import('@rasm/iconography/rendering/theme')]));
    const brand = FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, PACKAGE))).pipe(
        Effect.flatMap(decodeBrand),
        Effect.map(({ config }) => config.brand),
    );
    const defaultIcon = action?.default_icon ?? {};
    const store = yield* decodeSizes(Record.toEntries(icons));
    const toolbar = yield* decodeSizes(Record.toEntries(Predicate.isString(defaultIcon) ? { [actionSize]: defaultIcon } : defaultIcon));
    const iconTheme = yield* Effect.flatMap(theme === undefined ? brand : Effect.succeed(theme), Schema.decodeEffect(IconTheme.Input));
    const family = yield* IconFamily.load(join(root, file));
    const requests = Array.groupBy([...store.map(([size, path]) => ({ size, path, use: 'store' as const })), ...toolbar.map(([size, path]) => ({ size, path, use: 'action' as const }))], Struct.get('path'));
    return yield* Effect.forEach(
        Record.toEntries(requests),
        ([fileName, fileRequests]) => {
            const width = Number.ReducerMax.combineAll(fileRequests.map(Struct.get('size')));
            return Renderer.use((renderer) => renderer.png(family, { theme: iconTheme, frame: frame(width, Array.headNonEmpty(fileRequests).use) })).pipe(Effect.map((image) => ({ type: 'asset', fileName, source: image }) as const));
        },
        { concurrency: 'unbounded' },
    ).pipe(Effect.provide(Resvg.layer()));
});

const findSources = Effect.fnUntraced(function* (root: string, manifest: BuildManifest) {
    const config = yield* ExtensionError.call(root, () => resolveConfig({ root, configLoader: 'native', logLevel: 'silent' }, 'build'), { _tag: 'Unreadable' });
    const resolveId = createIdResolver(config);
    const environment = new BuildEnvironment('client', config);
    const { assets, generated } = yield* manifest.sources(config);
    return yield* Effect.forEach(
        [...manifest.chunks, ...assets],
        ({ id }) => ExtensionError.call(id, () => resolveId(environment, join(root, generated.has(id) ? withoutExtension(id) : id)), { _tag: 'Unreadable' }).pipe(Effect.filterOrFail(Predicate.isNotUndefined, () => ExtensionError.of({ _tag: 'Unavailable' }, id))),
        { concurrency: 'unbounded' },
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { extensionVite };
