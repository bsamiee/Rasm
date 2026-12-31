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
const UNSIZED_ICON = 512;

// --- [TYPES] ---------------------------------------------------------------------------

interface IconOptions {
    readonly file?: string;
    readonly theme?: typeof IconTheme.Input.Encoded;
    readonly frame?: typeof fitIcon;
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
    static readonly #text = (root: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, ExtensionManifest.file)));
    static readonly #decode = Schema.decodeEffect(Schema.fromJsonString(BuildManifest));
    static readonly #inspect = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([BuildManifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Never) })])));
    static readonly #is = Schema.is(BuildManifest);
    static readonly read = (root: string) => Effect.flatMap(BuildManifest.#text(root), BuildManifest.#decode);
    static readonly inspect = (root: string) =>
        Effect.flatMap(BuildManifest.#text(root), BuildManifest.#inspect).pipe(
            Effect.map(Option.liftPredicate(BuildManifest.#is)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );

    sources({ root, publicDir }: Pick<ResolvedConfig, 'root' | 'publicDir'>) {
        const resources = listPaths(this.web_accessible_resources).filter((path) => !path.includes('*'));
        const pages = listPaths([this.action?.default_popup, this.options_page, this.options_ui, this.side_panel, this.devtools_page, this.chrome_url_overrides, this.mime_types_handler, this.sandbox, resources.filter((path) => path.endsWith('.html'))]);
        const chunks = [...Array.fromNullishOr(this.background?.service_worker).map(scriptEntry), ...pages.map((id) => ({ id }))];
        const scripts = listPaths(this.content_scripts.map(Struct.get('js')));
        const emitted = new Set([...listPaths([this.icons, this.action?.default_icon, this.background?.service_worker]), ...scripts, ...chunks.map(Struct.get('id'))]);
        const files = listPaths([this.content_scripts.map(Struct.get('css')), this.storage, this.declarative_net_request, resources]).filter((path) => !emitted.has(path) && !path.includes('*'));
        const sources = [...scripts.map((fileName) => ({ ...scriptEntry(fileName), bundle: compile })), ...files.map((id) => ({ id, fileName: id, bundle: undefined }))];
        return FileSystem.FileSystem.use((fs) =>
            Effect.all({
                chunks: Effect.succeed(chunks),
                assets: publicDir === '' ? Effect.succeed(sources) : Effect.filter(sources, ({ fileName }) => Effect.map(fs.exists(join(publicDir, fileName)), (isPublic) => !isPublic)),
                generated: Effect.filter(pages, (id) => Effect.map(fs.exists(join(root, id)), (exists) => !exists)).pipe(Effect.map((missing) => new Map(missing.map((id) => [id, withoutExtension(id)])))),
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const listPaths = (value: unknown): readonly string[] => Array.dedupe(Predicate.isString(value) ? [value] : Object.values(Predicate.isObjectOrArray(value) ? value : {}).flatMap(listPaths));
const withoutExtension = (path: string) => path.replace(/\.(?:html|js)$/v, '');
const scriptEntry = (fileName: string) => ({ id: withoutExtension(fileName), fileName });

const compile = (context: Rolldown.PluginContext, entry: string, plugins: () => readonly PluginOption[], output: Pick<Rolldown.OutputOptions, 'name' | 'exports'> = {}) => {
    const { config } = context.environment;
    return Effect.promise(() =>
        build({
            ...Struct.pick(config, ['define', 'resolve']),
            root: config.root,
            mode: config.mode,
            configFile: false,
            logLevel: 'warn',
            plugins: [buildDefaults(), workspace(), ...plugins()],
            build: { ...Struct.pick(config.build, ['target', 'minify']), write: false, assetsInlineLimit: () => true, rolldownOptions: { input: entry, preserveEntrySignatures: output.name === undefined ? false : 'strict', output: { format: 'iife', codeSplitting: false, ...output } } },
        }),
    ).pipe(
        Effect.flatMap((outputs) => Effect.fromOption(Array.findFirst(Array.ensure(outputs), (result) => 'output' in result))),
        Effect.map(({ output: [chunk, ...others] }) => (Array.isReadonlyArrayEmpty(others) ? chunk : context.error(`${entry} built ${[chunk, ...others].map(Struct.get('fileName')).join(', ')}, where a script takes one output`))),
        Effect.tap(({ moduleIds }) => Effect.sync(() => moduleIds.filter((module) => !module.startsWith('\0')).forEach((module) => context.addWatchFile(module.replace(/\?.*/v, ''))))),
    );
};

const INJECTIONS = {
    function: (context: Rolldown.PluginContext, entry: string, plugins: () => readonly PluginOption[]) =>
        Effect.map(compile(context, entry, plugins, { name: 'injected', exports: 'named' }), ({ code, exports }) => exports.map((name) => `${name === 'default' ? 'export default function' : `export const ${name} = function`} (...args) { ${code}; return injected.${name}(...args); }`).join('\n')),
    script: (context: Rolldown.PluginContext, entry: string, plugins: () => readonly PluginOption[]) => Effect.map(compile(context, entry, plugins), ({ code }) => `export const path = ${Formatter.formatJson(context.getFileName(context.emitFile({ type: 'asset', name: `${parse(entry).name}.js`, source: code })))};`),
};

const decodeBrand = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.NonEmptyString }) })));
const decodeSizes = Schema.decodeEffect(Schema.Array(Schema.Tuple([Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), Schema.String])));

const fitIcon = (width: number, use: 'action' | 'store'): Frame => (use === 'store' && width === STORE_ICON.width ? { _tag: 'OpticalPad', ...STORE_ICON, snap: { minimumStemWidth: 1 } } : { _tag: 'Square', width, snap: { minimumStemWidth: 1 } });

const drawIcons = Effect.fnUntraced(function* (root: string, { icons, action }: BuildManifest, { file, theme, frame = fitIcon }: IconOptions & { readonly file: string }) {
    const [{ IconFamily }, { Renderer }, { Resvg }, { IconTheme }] = yield* Effect.promise(() => Promise.all([import('@rasm/iconography/family'), import('@rasm/iconography/rendering/renderer'), import('@rasm/iconography/rendering/resvg.node'), import('@rasm/iconography/rendering/theme')]));
    const brand = FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, PACKAGE))).pipe(
        Effect.flatMap(decodeBrand),
        Effect.map(({ config }) => config.brand),
    );
    const defaultIcon = action?.default_icon ?? {};
    const store = yield* decodeSizes(Record.toEntries(icons));
    const toolbar = yield* decodeSizes(Record.toEntries(Predicate.isString(defaultIcon) ? { [UNSIZED_ICON]: defaultIcon } : defaultIcon));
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
    const { chunks, assets, generated } = yield* manifest.sources(config);
    return yield* Effect.forEach([...chunks, ...assets], ({ id }) => ExtensionError.call(id, () => resolveId(environment, join(root, generated.get(id) ?? id)), { _tag: 'Unreadable' }).pipe(Effect.filterOrFail(Predicate.isNotUndefined, () => ExtensionError.of({ _tag: 'Unavailable' }, id))), {
        concurrency: 'unbounded',
    });
});

const extensionVite = Object.assign(
    ({ plugins = Array.empty, icon: { file = 'icons/mark.svg', ...painting } = {} }: { readonly plugins?: () => readonly PluginOption[]; readonly icon?: IconOptions } = {}): PluginOption[] => {
        const scripts = new Map<string, string>();
        return [
            buildDefaults(),
            workspace(),
            emitFiles({ files: (root) => Effect.map(BuildManifest.read(root), ({ default_locale }) => ({ include: [ExtensionManifest.file, ...Array.fromNullishOr(default_locale).flatMap((locale) => ['*', locale].map((folder) => posix.join(LOCALES, folder, 'messages.json')))] })) }),
            ...plugins(),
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
                        return INJECTIONS[id.endsWith('?script') ? 'script' : 'function'](this, id.slice(1, id.indexOf('?')), plugins).pipe(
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
                        Effect.map(({ minimum_chrome_version }): UserConfig => ({
                            build: {
                                ...UndefinedOr.map(minimum_chrome_version, (version) => ({ target: `chrome${version}` })),
                                assetsInlineLimit: () => true,
                                modulePreload: { polyfill: false },
                                sourcemap: true,
                                ...Struct.pick(buildOptions, ['target', 'assetsInlineLimit', 'modulePreload', 'sourcemap']),
                                rolldownOptions: { input: NO_ENTRY },
                            },
                        })),
                        Effect.provide(layer),
                        Effect.runPromise,
                    ),
                buildStart() {
                    const { config } = this.environment;
                    const { root } = config;
                    return Effect.gen({ self: this }, function* () {
                        [ExtensionManifest.file, LOCALES, posix.dirname(file), PACKAGE].forEach((path) => {
                            this.addWatchFile(join(root, path));
                        });
                        const manifest = yield* BuildManifest.read(root);
                        const { chunks, assets, generated } = yield* manifest.sources(config);
                        scripts.clear();
                        generated.forEach((script, page) => {
                            const path = normalizePath(join(root, page));
                            this.addWatchFile(path);
                            scripts.set(path, `./${posix.basename(script)}`);
                        });
                        chunks.forEach((chunk) => {
                            this.emitFile({ type: 'chunk', ...chunk, id: normalizePath(join(root, chunk.id)) });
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
                                            : (yield* bundle(this, path, plugins)).code;
                                    return { type: 'asset', fileName, source } as const;
                                }),
                            { concurrency: 'unbounded' },
                        );
                        const hasNoIcons = manifest.action?.default_icon === undefined && Record.isEmptyReadonlyRecord(manifest.icons);
                        [...files, ...(hasNoIcons ? [] : yield* drawIcons(root, manifest, { file, ...painting }))].forEach((asset) => {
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { extensionVite };
