import { isAbsolute, join, posix, relative, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { Array, Effect, FileSystem, Option, Predicate, Record, Schema, SchemaGetter, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { BuildEnvironment, build, createIdResolver, normalizePath, type PluginOption, resolveConfig, type UserConfig } from 'vite';
import { ExtensionError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = '@rasm/web-extension/vite.node';
const INJECTED = 'injected';
const LAYOUT = { manifest: 'manifest.json', locales: '_locales', messages: 'messages.json', icons: 'icons', mark: 'mark', package: 'package.json' } as const;
const QUERY = /\?.*$/u;
const LEADING_SLASHES = /^\/+/u;
const HTML_RESOURCE = /^[^*]+\.html$/u;
const SCRIPT_QUERY = /\?(?:injection|script)$/u;
const VIRTUAL_SCRIPT = /^\0.*\?(?:injection|script)$/u;
const SOURCE_EXT = /\.[cm]?[jt]sx?$/u;

// --- [MODELS] --------------------------------------------------------------------------

const ManifestPath = Schema.NonEmptyString.pipe(Schema.decode({ decode: SchemaGetter.transform((path) => posix.normalize(path.replace(LEADING_SLASHES, ''))), encode: SchemaGetter.passthrough() }));
const Chunk = Schema.Struct({ id: Schema.NonEmptyString });
const Page = ManifestPath.pipe(Schema.decodeTo(Chunk, { decode: SchemaGetter.transform((id) => ({ id })), encode: SchemaGetter.transform(({ id }) => id) }));
const Worker = ManifestPath.pipe(
    Schema.decodeTo(Schema.Struct({ ...Chunk.fields, fileName: Schema.NonEmptyString }), {
        decode: SchemaGetter.transform((fileName) => ({ id: posix.join(posix.dirname(fileName), posix.parse(fileName).name), fileName })),
        encode: SchemaGetter.transform(({ fileName }) => fileName),
    }),
);
const Resource = ManifestPath.pipe(
    Schema.decodeTo(Schema.Option(Chunk), {
        decode: SchemaGetter.transform((resource) => Option.liftPredicate({ id: resource }, ({ id }) => HTML_RESOURCE.test(id))),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Icons = Schema.Record(Schema.String, ManifestPath).check(Schema.isMinProperties(1));
const PackageBrand = Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.NonEmptyString }) }));
const decodePackageBrand = Schema.decodeEffect(PackageBrand);
const encodeJsonString = Schema.encodeSync(Schema.fromJsonString(Schema.String));

class Manifest extends Schema.Class<Manifest, { readonly brand: unique symbol }>('Manifest')({
    manifest_version: Schema.Literal(3),
    minimum_chrome_version: Schema.optionalKey(Schema.NonEmptyString),
    message_serialization: Schema.optionalKey(Schema.Literals(['json', 'structured_clone'])),
    icons: Schema.optionalKey(Icons),
    background: Schema.optionalKey(Schema.Struct({ service_worker: Worker, type: Schema.Literal('module') })),
    action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(Page), default_icon: Schema.optionalKey(Schema.Union([ManifestPath, Icons])) })),
    options_page: Schema.optionalKey(Page),
    options_ui: Schema.optionalKey(Schema.Struct({ page: Page })),
    side_panel: Schema.optionalKey(Schema.Struct({ default_path: Page })),
    devtools_page: Schema.optionalKey(Page),
    chrome_url_overrides: Schema.optionalKey(Schema.Record(Schema.String, Page)),
    mime_types_handler: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ handler_url: Page }))),
    sandbox: Schema.optionalKey(Schema.Struct({ pages: Schema.Array(Page) })),
    web_accessible_resources: Schema.Struct({ resources: Schema.Array(Resource) }).pipe(Schema.Array, Schema.optionalKey),
}) {
    // --- [READING]

    static readonly #text = (root: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, LAYOUT.manifest)));
    static readonly #decode = Schema.decodeEffect(Schema.fromJsonString(Manifest));
    static readonly #inspect = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([Manifest, Schema.Struct({ manifest_version: Schema.optionalKey(Schema.Never) })])));
    static readonly read = (root: string) => Effect.flatMap(Manifest.#text(root), Manifest.#decode);
    static readonly inspect = (root: string) =>
        Effect.flatMap(Manifest.#text(root), Manifest.#inspect).pipe(
            Effect.map(Option.liftPredicate(isManifest)),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );

    // --- [ENTRIES]

    chunks() {
        return Array.dedupe([
            ...Array.fromNullishOr(this.background?.service_worker),
            ...Array.fromNullishOr(this.action?.default_popup),
            ...Array.fromNullishOr(this.options_page),
            ...Array.fromNullishOr(this.options_ui?.page),
            ...Array.fromNullishOr(this.side_panel?.default_path),
            ...Array.fromNullishOr(this.devtools_page),
            ...Record.values(this.chrome_url_overrides ?? {}),
            ...Record.values(this.mime_types_handler ?? {}).map(Struct.get('handler_url')),
            ...(this.sandbox?.pages ?? []),
            ...(this.web_accessible_resources ?? []).flatMap(({ resources }) => Array.getSomes(resources)),
        ]);
    }
}

const isManifest = Schema.is(Manifest);

// --- [OPERATIONS] ----------------------------------------------------------------------

const compileIife = (
    context: { readonly environment: { readonly config: { readonly root: string; readonly build: { readonly target: NonNullable<UserConfig['build']>['target'] } } }; readonly addWatchFile: (id: string) => void; readonly error: (message: string) => never },
    { entry, plugins, name, exports }: { readonly entry: string; readonly plugins: readonly PluginOption[]; readonly name?: string; readonly exports?: 'auto' | 'default' | 'named' | 'none' },
) =>
    Effect.promise(() =>
        build({
            configFile: false,
            root: context.environment.config.root,
            logLevel: 'warn',
            plugins: [checks(), ...plugins],
            build: {
                write: false,
                ...UndefinedOr.map(context.environment.config.build.target, (target) => ({ target })),
                sourcemap: false,
                assetsInlineLimit: () => true,
                rolldownOptions: { input: entry, preserveEntrySignatures: name === undefined ? false : 'strict', output: { format: 'iife', codeSplitting: false, ...UndefinedOr.map(name, (global) => ({ name: global })), ...UndefinedOr.map(exports, (mode) => ({ exports: mode })) } },
            },
        }),
    ).pipe(
        Effect.flatMap((built) => Effect.fromOption(Array.findFirst(Array.ensure(built), (result) => 'output' in result))),
        Effect.filterOrFail(
            ({ output }) => output.length === 1,
            ({ output }) => context.error(`${name ?? 'script'} ${entry} built ${output.map(Struct.get('fileName')).join(', ')}, where it takes one output`),
        ),
        Effect.map(({ output }) => output[0]),
        Effect.tap(({ moduleIds }) => Effect.sync(() => moduleIds.filter((module) => !module.startsWith('\0')).forEach((module) => context.addWatchFile(module.replace(QUERY, ''))))),
    );

const SCRIPT_MODES = {
    injection: (context: Parameters<typeof compileIife>[0], { entry, plugins }: { readonly id: string; readonly entry: string; readonly plugins: readonly PluginOption[]; readonly scripts: Map<string, { readonly fileName: string; readonly entry: string; readonly code: string }> }) =>
        compileIife(context, { entry, plugins, name: INJECTED, exports: 'named' }).pipe(
            Effect.map(({ code, exports }) => ({
                code: exports.map((name) => `${name === 'default' ? 'export default function' : `export const ${name} = function`} (...args) { ${code}; return ${INJECTED}.${name}(...args); }`).join('\n'),
                moduleType: 'js' as const,
            })),
            Effect.runPromise,
        ),
    script: (context: Parameters<typeof compileIife>[0], { id, entry, plugins, scripts }: { readonly id: string; readonly entry: string; readonly plugins: readonly PluginOption[]; readonly scripts: Map<string, { readonly fileName: string; readonly entry: string; readonly code: string }> }) => {
        const rel = normalizePath(relative(context.environment.config.root, entry));
        if (rel === '' || rel === '..' || rel.startsWith('../') || isAbsolute(rel)) {
            return context.error(`?script entry ${entry} must be inside root ${context.environment.config.root}`);
        }
        const fileName = posix.join('scripts', rel.replace(SOURCE_EXT, '.js'));
        return compileIife(context, { entry, plugins }).pipe(
            Effect.map(({ code }) => {
                scripts.set(id, { fileName, entry, code });
                return { code: `export const path = ${encodeJsonString(fileName)};`, moduleType: 'js' as const };
            }),
            Effect.runPromise,
        );
    },
} as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const chromeExtension = Object.assign(
    ({ plugins = [] }: { readonly plugins?: readonly PluginOption[] } = {}): UserConfig => {
        const scripts = new Map<string, { readonly fileName: string; readonly entry: string; readonly code: string }>();
        return {
            plugins: [
                checks(),
                ...plugins,
                {
                    name: `${NAME}:scripts`,
                    enforce: 'pre',
                    sharedDuringBuild: true,
                    resolveId: {
                        order: 'pre',
                        filter: { id: SCRIPT_QUERY },
                        handler(source, importer, options) {
                            return this.resolve(source, importer, { ...options, skipSelf: true }).then((resolved) => (resolved?.external === false ? `\0${resolved.id}` : resolved));
                        },
                    },
                    load: {
                        filter: { id: VIRTUAL_SCRIPT },
                        handler(id) {
                            return SCRIPT_MODES[id.endsWith('?injection') ? 'injection' : 'script'](this, { id, entry: id.slice(1).replace(QUERY, ''), plugins, scripts });
                        },
                    },
                    generateBundle() {
                        const emitted = new Map<string, { readonly entry: string; readonly code: string }>();
                        scripts.forEach(({ fileName, entry, code }, id) => {
                            if (this.getModuleInfo(id) === null) {
                                return;
                            }
                            const prior = emitted.getOrInsert(fileName, { entry, code });
                            if (prior.entry !== entry) {
                                this.error(`?script output collision on ${fileName}: ${prior.entry} and ${entry}`);
                            }
                        });
                        emitted.forEach(({ code }, fileName) => {
                            this.emitFile({ type: 'asset', fileName, source: code });
                        });
                    },
                },
                {
                    name: NAME,
                    apply: 'build',
                    sharedDuringBuild: true,
                    config: ({ root = '.' }) =>
                        Manifest.read(resolve(root)).pipe(
                            Effect.map(({ minimum_chrome_version }) => ({ build: { ...UndefinedOr.map(minimum_chrome_version, (version) => ({ target: `chrome${version}` })), assetsInlineLimit: () => true, modulePreload: { polyfill: false }, sourcemap: true, rolldownOptions: { input: [] } } }) satisfies UserConfig),
                            Effect.provide(layer),
                            Effect.runPromise,
                        ),
                    configResolved({ root, configFileDependencies }) {
                        configFileDependencies.push(normalizePath(join(root, LAYOUT.manifest)));
                    },
                    buildStart() {
                        const { root } = this.environment.config;
                        return Effect.gen({ self: this }, function* () {
                            this.addWatchFile(join(root, LAYOUT.manifest));
                            this.addWatchFile(join(root, LAYOUT.locales));
                            const manifest = yield* Manifest.read(root);
                            manifest.chunks().forEach((entry) => {
                                this.emitFile({ type: 'chunk', ...entry, id: join(root, entry.id) });
                            });
                            const icons = Option.map(
                                Option.liftPredicate({ icons: manifest.icons ?? {}, action: manifest.action?.default_icon }, ({ icons: listed, action }) => action !== undefined || !Record.isEmptyRecord(listed)),
                                (request) =>
                                    Effect.gen({ self: this }, function* () {
                                        this.addWatchFile(join(root, LAYOUT.icons));
                                        this.addWatchFile(join(root, LAYOUT.package));
                                        const [{ ChromeIcons }, { Icon }, { ResvgRenderer }, { Theme }] = yield* Effect.promise(() =>
                                            Promise.all([import('@rasm/iconography/platforms/chrome'), import('@rasm/iconography/icon'), import('@rasm/iconography/rendition/renderer.node'), import('@rasm/iconography/rendition/theme')]),
                                        );
                                        const [icon, { config }] = yield* Effect.all([Icon.fromDirectory(join(root, LAYOUT.icons), LAYOUT.mark), FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, LAYOUT.package))).pipe(Effect.flatMap(decodePackageBrand))], { concurrency: 'unbounded' });
                                        const { files } = yield* ChromeIcons.build(icon, { ...request, theme: yield* Schema.decodeEffect(Theme)({ color: config.brand }) }).pipe(Effect.provide(ResvgRenderer.layer));
                                        Record.toEntries(files).forEach(([fileName, source]) => {
                                            this.emitFile({ type: 'asset', fileName, source });
                                        });
                                    }).pipe(Effect.provide(Digest.layerWebCrypto)),
                            );
                            yield* Effect.all([emitFiles(this, { root, include: [LAYOUT.manifest, posix.join(LAYOUT.locales, '*', LAYOUT.messages)] }), Effect.transposeOption(icons)], { concurrency: 'unbounded', discard: true });
                        }).pipe(Effect.provide(layer), Effect.runPromise);
                    },
                },
            ],
        };
    },
    {
        entries: Effect.fnUntraced(function* (root: string) {
            return yield* Option.match(yield* Manifest.inspect(root), {
                onNone: () => Effect.succeedNone,
                onSome: Effect.fnUntraced(function* (manifest) {
                    const config = yield* Effect.tryPromise({ try: () => resolveConfig({ root, configLoader: 'native', logLevel: 'silent' }, 'build'), catch: ExtensionError.from({ _tag: 'Unreadable' }, root) });
                    const resolveId = createIdResolver(config);
                    const environment = new BuildEnvironment('client', config);
                    return yield* Effect.forEach(manifest.chunks(), ({ id }) => Effect.tryPromise({ try: () => resolveId(environment, join(root, id)), catch: ExtensionError.from({ _tag: 'Unreadable' }, id) }).pipe(Effect.filterOrFail(Predicate.isNotUndefined, () => ExtensionError.of({ _tag: 'Unavailable' }, id))), {
                        concurrency: 'unbounded',
                    });
                }, Effect.asSome),
            });
        }),
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { chromeExtension };
