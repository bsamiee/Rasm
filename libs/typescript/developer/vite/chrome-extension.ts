import { join, posix, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Array, Effect, FileSystem, Match, Option, Record, Schema, SchemaGetter, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { build, normalizePath, type Plugin, type UserConfig } from 'vite';
import { checks } from '#/checks';
import { emitFiles } from '#/emit-files';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = '@rasm/vite/chrome-extension';
const LAYOUT = { manifest: 'manifest.json', locales: '_locales', messages: 'messages.json', icons: 'icons', mark: 'mark', package: 'package.json' } as const;
const INJECTION = { query: /\?.*$/u, global: 'injected' };
const STORE_ICON = { size: 128, artwork: 96 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ManifestPath = Schema.NonEmptyString.pipe(Schema.decode({ decode: SchemaGetter.transform((path) => posix.normalize(path.replace(/^\/+/u, ''))), encode: SchemaGetter.passthrough() }));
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
        decode: SchemaGetter.transform((resource) => Option.liftPredicate({ id: resource }, ({ id }) => /^[^*]+\.html$/u.test(id))),
        encode: SchemaGetter.forbidden(() => 'a web-accessible resource encodes from its manifest text alone'),
    }),
);
const Manifest = Schema.fromJsonString(
    Schema.Struct({
        minimum_chrome_version: Schema.optionalKey(Schema.NonEmptyString),
        icons: Schema.optionalKey(Schema.Record(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), ManifestPath).check(Schema.isMinProperties(1))),
        background: Schema.optionalKey(Schema.Struct({ service_worker: Worker, type: Schema.Literal('module') })),
        action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(Page) })),
        options_page: Schema.optionalKey(Page),
        options_ui: Schema.optionalKey(Schema.Struct({ page: Page })),
        side_panel: Schema.optionalKey(Schema.Struct({ default_path: Page })),
        devtools_page: Schema.optionalKey(Page),
        chrome_url_overrides: Schema.optionalKey(Schema.Record(Schema.String, Page)),
        sandbox: Schema.optionalKey(Schema.Struct({ pages: Schema.Array(Page) })),
        web_accessible_resources: Schema.Struct({ resources: Schema.Array(Resource) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
const PackageBrand = Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.NonEmptyString }) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (root: string) => Effect.flatMap(FileSystem.FileSystem, (fs) => fs.readFileString(join(root, LAYOUT.manifest))).pipe(Effect.flatMap(Schema.decodeEffect(Manifest)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const chromeExtension = (): Plugin[] => [
    {
        name: `${NAME}:injection`,
        enforce: 'pre',
        sharedDuringBuild: true,
        resolveId: {
            order: 'pre',
            filter: { id: /\?injection$/u },
            handler(source, importer, options) {
                return this.resolve(source, importer, { ...options, skipSelf: true }).then((resolved) => (resolved?.external === false ? `\0${resolved.id}` : resolved));
            },
        },
        load: {
            filter: { id: /^\0.*\?injection$/u },
            handler(id) {
                const entry = id.slice(1).replace(INJECTION.query, '');
                return Effect.promise(() =>
                    build({
                        configFile: false,
                        root: this.environment.config.root,
                        logLevel: 'warn',
                        plugins: [checks()],
                        build: { write: false, target: this.environment.config.build.target, sourcemap: false, assetsInlineLimit: () => true, lib: { entry, formats: ['iife'], name: INJECTION.global }, rolldownOptions: { output: { codeSplitting: false, exports: 'named' } } },
                    }),
                ).pipe(
                    Effect.flatMap((built) => Effect.fromOption(Array.findFirst(Array.ensure(built), (result) => 'output' in result))),
                    Effect.filterOrFail(
                        ({ output }) => output.length === 1,
                        ({ output }) => this.error(`injection ${entry} built ${output.map(Struct.get('fileName')).join(', ')}, where it takes one output`),
                    ),
                    Effect.map(({ output }) => output[0]),
                    Effect.tap(({ moduleIds }) =>
                        Effect.sync(() => {
                            moduleIds
                                .filter((module) => !module.startsWith('\0'))
                                .forEach((module) => {
                                    this.addWatchFile(module.replace(INJECTION.query, ''));
                                });
                        }),
                    ),
                    Effect.map(({ code, exports }) => ({
                        code: exports.map((name) => `${name === 'default' ? 'export default function' : `export const ${name} = function`} (...args) { ${code}; return ${INJECTION.global}.${name}(...args); }`).join('\n'),
                        moduleType: 'js' as const,
                        description: `Self-contained IIFE injection wrapper for ${entry}`,
                    })),
                    Effect.runPromise,
                );
            },
        },
    },
    {
        name: NAME,
        apply: 'build',
        sharedDuringBuild: true,
        config: ({ root = '.' }) =>
            read(resolve(root)).pipe(
                Effect.map(
                    ({ minimum_chrome_version }) =>
                        ({
                            build: {
                                ...UndefinedOr.map(minimum_chrome_version, (version) => ({ target: `chrome${version}` })),
                                assetsInlineLimit: () => true,
                                modulePreload: { polyfill: false },
                                sourcemap: true,
                                rolldownOptions: { input: [] },
                            },
                        }) satisfies UserConfig,
                ),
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
                const manifest = yield* read(root);
                Array.dedupe([
                    ...Array.fromNullishOr(manifest.background?.service_worker),
                    ...Array.fromNullishOr(manifest.action?.default_popup),
                    ...Array.fromNullishOr(manifest.options_page),
                    ...Array.fromNullishOr(manifest.options_ui?.page),
                    ...Array.fromNullishOr(manifest.side_panel?.default_path),
                    ...Array.fromNullishOr(manifest.devtools_page),
                    ...Record.values(manifest.chrome_url_overrides ?? {}),
                    ...(manifest.sandbox?.pages ?? []),
                    ...(manifest.web_accessible_resources ?? []).flatMap(({ resources }) => Array.getSomes(resources)),
                ]).forEach((entry) => {
                    this.emitFile({ type: 'chunk', ...entry, id: join(root, entry.id) });
                });
                const icons = Option.map(Option.fromUndefinedOr(manifest.icons), (listed) =>
                    Effect.gen({ self: this }, function* () {
                        this.addWatchFile(join(root, LAYOUT.icons));
                        this.addWatchFile(join(root, LAYOUT.package));
                        const [{ Frame }, { Icon }, { Renderer }, { Theme }] = yield* Effect.promise(() => Promise.all([import('@rasm/iconography/rendition/frame'), import('@rasm/iconography/source/icon'), import('@rasm/iconography/rendition/renderer.node'), import('@rasm/iconography/rendition/theme')]));
                        const [icon, { config }] = yield* Effect.all([Icon.fromDirectory(join(root, LAYOUT.icons), LAYOUT.mark), Effect.flatMap(FileSystem.FileSystem, (fs) => fs.readFileString(join(root, LAYOUT.package))).pipe(Effect.flatMap(Schema.decodeEffect(PackageBrand)))], { concurrency: 'unbounded' });
                        const [theme, renderer] = yield* Effect.all([Schema.decodeEffect(Theme)({ color: config.brand }), Effect.provide(Renderer, Renderer.layer)]);
                        yield* Effect.forEach(
                            Record.toEntries(listed),
                            ([size, fileName]) =>
                                renderer
                                    .png(icon, {
                                        theme,
                                        frame: Match.value(Number(size)).pipe(
                                            Match.when(STORE_ICON.size, (width) => Frame.cases.OpticalPad.make({ width, padding: (width - STORE_ICON.artwork) / 2 / width })),
                                            Match.orElse((width) => Frame.square(icon.select(width), width)),
                                        ),
                                    })
                                    .pipe(
                                        Effect.tap((source) =>
                                            Effect.sync(() => {
                                                this.emitFile({ type: 'asset', fileName, source });
                                            }),
                                        ),
                                    ),
                            { concurrency: 'unbounded', discard: true },
                        );
                    }).pipe(Effect.provide(Digest.layerWebCrypto)),
                );
                yield* Effect.all([emitFiles(this, { root, include: [LAYOUT.manifest, posix.join(LAYOUT.locales, '*', LAYOUT.messages)] }), Effect.transposeOption(icons)], { concurrency: 'unbounded', discard: true });
            }).pipe(Effect.provide(layer), Effect.runPromise);
        },
    },
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { chromeExtension };
