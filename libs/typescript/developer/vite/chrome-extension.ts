import { join, posix, resolve } from 'node:path';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { Array, Effect, FileSystem, Predicate, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { build, normalizePath, type UserConfig, type UserConfigFnPromise } from 'vite';
import { checks } from '#/checks';
import { emitFiles } from '#/emit-files';
import { BuildError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const INJECTION = { query: /\?.*$/u, global: 'injected' };

// --- [MODELS] --------------------------------------------------------------------------

const ManifestPath = Schema.NonEmptyString.pipe(Schema.decode({ decode: SchemaGetter.transform((path) => posix.normalize(path.replace(/^\/+/u, ''))), encode: SchemaGetter.passthrough() }));
const ExtensionManifest = Schema.fromJsonString(
    Schema.Struct({
        minimum_chrome_version: Schema.optionalKey(Schema.NonEmptyString),
        icons: Schema.optionalKey(Schema.Record(Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), ManifestPath)),
        background: Schema.optionalKey(Schema.Struct({ service_worker: ManifestPath })),
        action: Schema.optionalKey(Schema.Struct({ default_popup: Schema.optionalKey(ManifestPath) })),
        side_panel: Schema.optionalKey(Schema.Struct({ default_path: ManifestPath })),
        options_ui: Schema.optionalKey(Schema.Struct({ page: ManifestPath })),
        web_accessible_resources: Schema.Struct({ resources: Schema.Array(ManifestPath) }).pipe(Schema.Array, Schema.optionalKey),
    }),
);
const PackageBrand = Schema.fromJsonString(Schema.Struct({ config: Schema.Struct({ brand: Schema.NonEmptyString }) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const chrome = (directory: string): UserConfigFnPromise =>
    Effect.fnUntraced(
        function* () {
            const [fs, context] = yield* Effect.all([FileSystem.FileSystem, Effect.context<NodeServices>()]);
            const root = resolve(directory);
            const manifestPath = join(root, 'manifest.json');
            const manifest = yield* fs.readFileString(manifestPath).pipe(Effect.flatMap(Schema.decodeEffect(ExtensionManifest)));
            const sources = Array.dedupe(
                [
                    manifest.background?.service_worker.replace(/\.[^./]+$/u, '.ts'),
                    manifest.action?.default_popup,
                    manifest.side_panel?.default_path,
                    manifest.options_ui?.page,
                    ...(manifest.web_accessible_resources ?? []).flatMap(({ resources }) => resources.filter((resource) => resource.endsWith('.html') && !resource.includes('*'))),
                ].filter(Predicate.isNotUndefined),
            );
            return {
                build: {
                    ...(manifest.minimum_chrome_version !== undefined && { target: `chrome${manifest.minimum_chrome_version}` }),
                    assetsInlineLimit: () => true,
                    modulePreload: { polyfill: false },
                    sourcemap: true,
                    rolldownOptions: { input: Record.fromIterableWith(sources, (source) => [source.replace(/\.[^./]+$/u, ''), join(root, source)]), output: { entryFileNames: '[name].js' } },
                },
                plugins: [
                    checks(),
                    {
                        name: '@rasm/vite/chrome-extension:injection',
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
                                return Effect.tryPromise({
                                    try: () =>
                                        build({
                                            configFile: false,
                                            root: this.environment.config.root,
                                            logLevel: 'warn',
                                            plugins: [checks()],
                                            build: { write: false, target: this.environment.config.build.target, sourcemap: false, assetsInlineLimit: () => true, lib: { entry, formats: ['iife'], name: INJECTION.global }, rolldownOptions: { output: { codeSplitting: false, exports: 'named' } } },
                                        }),
                                    catch: BuildError.of({ _tag: 'Failed' }, entry),
                                }).pipe(
                                    Effect.flatMap((built) => Effect.fromOption(Array.findFirst(Array.ensure(built), (result) => 'output' in result))),
                                    Effect.filterOrFail(
                                        ({ output }) => output.length === 1,
                                        ({ output }) => BuildError.of({ _tag: 'Unsupported', value: `outputs ${output.map(Struct.get('fileName')).join(', ')}` }, entry)(),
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
                                    Effect.runPromiseWith(context),
                                );
                            },
                        },
                    },
                    {
                        name: '@rasm/vite/chrome-extension:manifest',
                        sharedDuringBuild: true,
                        configResolved({ configFileDependencies }) {
                            configFileDependencies.push(normalizePath(manifestPath));
                        },
                        generateBundle() {
                            return Effect.gen({ self: this }, function* () {
                                this.addWatchFile(join(root, '_locales'));
                                const rendering = yield* Effect.cached(
                                    Effect.gen({ self: this }, function* () {
                                        this.addWatchFile(join(root, 'package.json'));
                                        this.addWatchFile(join(root, 'icons'));
                                        const [{ Frame }, { Icon }, { Renderer }, { Theme }] = yield* Effect.tryPromise({
                                            try: () => Promise.all([import('@rasm/iconography/frame'), import('@rasm/iconography/icon'), import('@rasm/iconography/node/renderer'), import('@rasm/iconography/theme')]),
                                            catch: BuildError.of({ _tag: 'Failed' }, '@rasm/iconography'),
                                        });
                                        const [icon, { config }] = yield* Effect.all([Icon.fromDirectory(join(root, 'icons'), 'mark'), fs.readFileString(join(root, 'package.json')).pipe(Effect.flatMap(Schema.decodeEffect(PackageBrand)))], { concurrency: 'unbounded' });
                                        return { Frame, icon, theme: yield* Schema.decodeEffect(Theme)({ color: config.brand }), renderer: yield* Effect.provide(Renderer, Renderer.layer) };
                                    }),
                                );
                                yield* emitFiles(this, { root, include: ['manifest.json', '_locales/*/messages.json'] });
                                yield* Effect.forEach(
                                    Record.toEntries(manifest.icons ?? {}),
                                    ([size, fileName]) =>
                                        Effect.flatMap(rendering, ({ Frame, icon, theme, renderer }) => {
                                            const width = Number(size);
                                            return renderer.png(icon, { theme, frame: width === 128 ? Frame.cases.OpticalPad.make({ width, padding: 16 }) : Frame.square(icon.select(width), width) });
                                        }).pipe(
                                            Effect.tap((source) =>
                                                Effect.sync(() => {
                                                    this.emitFile({ type: 'asset', fileName, source });
                                                }),
                                            ),
                                        ),
                                    { concurrency: 'unbounded', discard: true },
                                );
                            }).pipe(Effect.provide(Digest.layerWebCrypto), Effect.runPromiseWith(context));
                        },
                    },
                ],
            } satisfies UserConfig;
        },
        Effect.provide(layer),
        Effect.runPromise,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { chrome };
