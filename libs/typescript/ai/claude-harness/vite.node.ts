import { Buffer } from 'node:buffer';
import { basename, dirname, join, posix, resolve } from 'node:path';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/run';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { Array, ByteSize, Effect, FileSystem, Option, Path, Predicate, Record, Schema, Struct } from 'effect';
import { normalizePath, type UserConfig, type UserConfigFnPromise } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOOKS = 'hooks';
const LIMITS = { module: ByteSize.mebibytes(1), wasm: ByteSize.mebibytes(64) };
const NAME = '@rasm/claude-harness/vite';
const MANIFESTS = { hooks: `${HOOKS}/hooks.json`, plugin: '.claude-plugin/plugin.json' };

// --- [MODELS] --------------------------------------------------------------------------

const HooksManifest = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ modules: Schema.NonEmptyArray(Schema.NonEmptyString) }), [Schema.Record(Schema.String, Schema.Unknown)]));
const PluginManifest = Schema.fromJsonString(Schema.Struct({ types: Schema.optionalKey(Schema.NonEmptyString) }));
const PackageManifest = Schema.fromJsonString(Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const stem = (module: string) => posix.join(posix.dirname(module), posix.parse(module).name);

// --- [COMPOSITION] ---------------------------------------------------------------------

const claudeCodePlugin = (directory: string): UserConfigFnPromise =>
    Effect.fnUntraced(
        function* () {
            const [fs, path, context] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.context<NodeServices>()]);
            const root = resolve(directory);
            const hooksPath = join(root, MANIFESTS.hooks);
            const { modules } = yield* fs.readFileString(hooksPath).pipe(Effect.flatMap(Schema.decodeEffect(HooksManifest)));
            return {
                build: {
                    emptyOutDir: false,
                    lib: { entry: Record.fromIterableWith(modules, (module) => [stem(module), join(root, HOOKS, module)]), formats: ['es'] },
                    target: 'esnext',
                    rolldownOptions: {
                        external: ['claude-code'],
                        output: {
                            entryFileNames: ({ isEntry, name }) => (isEntry ? `${HOOKS}/[name].js` : `${HOOKS}/${posix.basename(name)}-[hash].js`),
                            minify: { compress: false, mangle: false, codegen: { removeWhitespace: true } },
                            preserveModules: true,
                            topLevelVar: false,
                        },
                    },
                },
                plugins: [
                    checks(),
                    {
                        name: NAME,
                        sharedDuringBuild: true,
                        configResolved({ configFileDependencies }) {
                            configFileDependencies.push(normalizePath(hooksPath));
                        },
                        buildStart() {
                            [hooksPath, join(root, MANIFESTS.plugin), join(root, 'package.json')].forEach((file) => {
                                this.addWatchFile(file);
                            });
                            return fs.readFileString(join(root, 'package.json')).pipe(
                                Effect.flatMap(Schema.decodeEffect(PackageManifest)),
                                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({ files: [] })),
                                Effect.flatMap(({ files = [] }) => emitFiles(this, { root, include: files })),
                                Effect.asVoid,
                                Effect.runPromiseWith(context),
                            );
                        },
                        resolveId: {
                            order: 'pre',
                            filter: { id: /^sh-syntax(?:\/sync)?$/u },
                            handler(source, importer) {
                                const sync = source === 'sh-syntax/sync';
                                return this.resolve('sh-syntax/main.wasm', importer).then((wasm) => wasm && { id: join(dirname(wasm.id), sync ? 'lib/sync/processor.js' : 'lib/common.js'), meta: sync ? { [NAME]: wasm.id } : {} });
                            },
                        },
                        generateBundle(_, bundle) {
                            const chunks = Record.values(bundle).filter((file) => file.type === 'chunk');
                            const wasm = new Set(
                                chunks
                                    .flatMap(({ moduleIds }) => moduleIds)
                                    .map((id): unknown => this.getModuleInfo(id)?.meta[NAME])
                                    .filter(Predicate.isString),
                            );
                            return Effect.forEach(wasm, (file) => emitFiles(this, { root: dirname(file), include: [basename(file)], dest: HOOKS }), { concurrency: 'unbounded' }).pipe(
                                Effect.map((emitted) =>
                                    [...chunks.map(({ fileName, code }) => ({ fileName, size: ByteSize.bytes(Buffer.byteLength(code)), limit: LIMITS.module })), ...emitted.flat().map(({ fileName, source }) => ({ fileName, size: ByteSize.bytes(source.byteLength), limit: LIMITS.wasm }))]
                                        .filter(({ size, limit }) => ByteSize.isGreaterThan(size, limit))
                                        .map(({ fileName, size, limit }) => `${fileName} is ${ByteSize.format(size)}, over the ${ByteSize.format(limit)} limit`),
                                ),
                                Effect.flatMap((oversized) => Effect.sync(() => this.error(oversized.join('; '))).pipe(Effect.when(Effect.succeed(Array.isReadonlyArrayNonEmpty(oversized))))),
                                Effect.asVoid,
                                Effect.runPromiseWith(context),
                            );
                        },
                        writeBundle({ dir }, bundle) {
                            return Effect.gen({ self: this }, function* () {
                                const outDir = yield* Effect.fromNullishOr(dir);
                                const [hooks, plugin] = yield* Effect.all([fs.readFileString(hooksPath).pipe(Effect.flatMap(Schema.decodeEffect(HooksManifest))), fs.readFileString(join(root, MANIFESTS.plugin))], { concurrency: 'unbounded' });
                                const { types } = yield* Schema.decodeEffect(PluginManifest)(plugin);
                                const manifests = {
                                    [MANIFESTS.hooks]: yield* Schema.encodeEffect(HooksManifest)({ ...hooks, modules: Array.map(hooks.modules, (module) => `./${stem(module)}.js`) }),
                                    [MANIFESTS.plugin]: plugin,
                                    ...(types !== undefined && { [posix.normalize(types)]: yield* fs.readFileString(Option.getOrElse(path.resolveWithin(root, types), () => this.error(`types ${types} resolves outside the plugin root ${root}`))) }),
                                };
                                yield* Effect.forEach(
                                    Record.toEntries(manifests),
                                    ([file, source]) =>
                                        Effect.when(
                                            fs.makeDirectory(dirname(join(outDir, file)), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(join(outDir, file), source))),
                                            fs.readFileString(join(outDir, file)).pipe(
                                                Effect.map((held) => held !== source),
                                                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(true)),
                                            ),
                                        ),
                                    { concurrency: 'unbounded', discard: true },
                                );
                                const kept = new Set([...Record.values(bundle).map(Struct.get('fileName')), ...Record.keys(manifests)].map((file) => file.split('/').slice(0, 2).join('/')));
                                yield* Effect.forEach(
                                    (yield* fs.readDirectory(join(outDir, HOOKS))).filter((name) => !kept.has(posix.join(HOOKS, name))),
                                    (name) => fs.remove(join(outDir, HOOKS, name), { recursive: true }),
                                    { concurrency: 'unbounded', discard: true },
                                );
                                yield* run(['claude', 'plugin', 'validate', outDir]);
                            }).pipe(Effect.runPromiseWith(context));
                        },
                    },
                ],
            } satisfies UserConfig;
        },
        Effect.provide(layer),
        Effect.runPromise,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { claudeCodePlugin };
