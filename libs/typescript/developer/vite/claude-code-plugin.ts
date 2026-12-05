import { Buffer } from 'node:buffer';
import { basename, dirname, join, posix } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/run';
import { Array, Cause, Effect, FileSystem, Path, PathFilter, Predicate, Record, Schema } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import type { UserConfig, UserConfigFnPromise } from 'vite';
import { checks } from '#/checks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOOKS = 'hooks';
const LIMITS = { module: 1_048_576, wasm: 67_108_864 } as const;
const NAME = '@rasm/vite/claude-code-plugin';
const MANIFESTS = { hooks: `${HOOKS}/hooks.json`, plugin: '.claude-plugin/plugin.json' } as const;
const SHELL_ENTRIES: ReadonlyMap<string, { readonly file: string; readonly wasm: boolean }> = new Map([
    ['sh-syntax', { file: 'lib/common.js', wasm: false }],
    ['sh-syntax/sync', { file: 'lib/sync/processor.js', wasm: true }],
]);

// --- [MODELS] --------------------------------------------------------------------------

const Hooks = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ modules: Schema.NonEmptyArray(Schema.String) }), [Schema.Record(Schema.String, Schema.Unknown)]));
const PluginManifest = Schema.fromJsonString(Schema.Struct({ types: Schema.optionalKey(Schema.String) }));
const Package = Schema.fromJsonString(Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const syncOutputs = Effect.fnUntraced(function* (out: string, bundle: Readonly<Record<string, unknown>>, manifests: Readonly<Record<string, string>>) {
    const fs = yield* FileSystem.FileSystem;
    const changed = yield* Effect.filter(Record.toEntries(manifests), ([file, source]) =>
        fs.readFileString(join(out, file)).pipe(
            Effect.map((held) => held !== source),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(true)),
        ),
    );
    yield* Effect.forEach(changed, ([file, source]) => Effect.andThen(fs.makeDirectory(dirname(join(out, file)), { recursive: true }), fs.writeFileString(join(out, file), source)), { discard: true });
    const kept = [...Object.keys(bundle), ...Object.keys(manifests)];
    const stale = (yield* fs.readDirectory(join(out, HOOKS))).map((name) => posix.join(HOOKS, name)).filter((file) => !Record.has(bundle, file) && !Record.has(manifests, file) && !kept.some((entry) => entry.startsWith(`${file}/`)));
    yield* Effect.forEach(stale, (file) => fs.remove(join(out, file), { recursive: true }), { discard: true });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const claudeCodePlugin = (directory: string): UserConfigFnPromise =>
    Effect.fnUntraced(
        function* () {
            const [fs, path, services] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.context<FileSystem.FileSystem | ChildProcessSpawner.ChildProcessSpawner>()]);
            const [hooks, plugin, { files = [] }] = yield* Effect.all([
                Effect.flatMap(fs.readFileString(join(directory, MANIFESTS.hooks)), Schema.decodeEffect(Hooks)),
                fs.readFileString(join(directory, MANIFESTS.plugin)),
                Effect.flatMap(fs.readFileString(join(directory, 'package.json')), Schema.decodeEffect(Package)),
            ]);
            const { types } = yield* Schema.decodeEffect(PluginManifest)(plugin);
            const found = files.length === 0 ? [] : yield* fs.glob(PathFilter.select([...files, PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })]), { root: directory });
            const copied = yield* Effect.forEach(found, (fileName) => Effect.map(fs.readFile(join(directory, fileName)), (source) => ({ type: 'asset' as const, fileName, source })), { concurrency: 'unbounded' });
            const typesPath = types === undefined ? undefined : yield* Effect.fromOption(path.resolveWithin(directory, types), () => new Cause.IllegalArgumentError(`types path escapes plugin root: ${types}`));
            const contract = types === undefined || typesPath === undefined ? {} : { [posix.normalize(types)]: yield* fs.readFileString(typesPath) };
            const names = Array.map(hooks.modules, (module) => posix.join(posix.dirname(module), posix.parse(module).name));
            const manifests = { [MANIFESTS.hooks]: yield* Schema.encodeEffect(Hooks)({ ...hooks, modules: Array.map(names, (name) => `./${name}.js`) }), [MANIFESTS.plugin]: plugin, ...contract };
            return {
                build: {
                    lib: { entry: Record.fromIterableWith(Array.zip(names, hooks.modules), ([name, module]) => [name, join(directory, HOOKS, module)]), formats: ['es'] },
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
                        config: () => ({ build: { emptyOutDir: false } }),
                        resolveId: {
                            order: 'pre',
                            filter: { id: /^sh-syntax(?:\/sync)?$/u },
                            handler(source, importer) {
                                const entry = SHELL_ENTRIES.get(source);
                                return entry === undefined ? undefined : this.resolve('sh-syntax/main.wasm', importer).then((wasm) => wasm && { id: join(dirname(wasm.id), entry.file), meta: entry.wasm ? { [NAME]: wasm.id } : {} });
                            },
                        },
                        generateBundle(_, bundle) {
                            const chunks = Object.values(bundle).filter((file) => file.type === 'chunk');
                            const wasm = new Set(
                                chunks
                                    .values()
                                    .flatMap(({ moduleIds }) => moduleIds)
                                    .map((id): unknown => this.getModuleInfo(id)?.meta[NAME])
                                    .filter(Predicate.isString),
                            );
                            return Effect.forEach(wasm, (wasmPath) => Effect.map(fs.readFile(wasmPath), (source) => ({ type: 'asset' as const, fileName: posix.join(HOOKS, basename(wasmPath)), source })), { concurrency: 'unbounded' }).pipe(
                                Effect.tap(Effect.forEach((asset) => Effect.sync(() => this.emitFile(asset)), { discard: true })),
                                Effect.tap(Effect.forEach(copied, (asset) => Effect.sync(() => this.emitFile(asset)), { discard: true })),
                                Effect.map((emitted) =>
                                    [...chunks.map(({ fileName, code }) => ({ fileName, bytes: Buffer.byteLength(code), limit: LIMITS.module })), ...emitted.map(({ fileName, source }) => ({ fileName, bytes: source.byteLength, limit: LIMITS.wasm }))]
                                        .filter(({ bytes, limit }) => bytes > limit)
                                        .map(({ fileName, bytes, limit }) => `  ${fileName}: ${bytes} bytes, limit ${limit}`),
                                ),
                                Effect.flatMap((over) => (over.length === 0 ? Effect.void : Effect.sync(() => this.error(['files over the Claude Code read limit', ...over].join('\n'))))),
                                Effect.runPromiseWith(services),
                            );
                        },
                        writeBundle({ dir }, bundle) {
                            return Effect.fromNullishOr(dir).pipe(
                                Effect.flatMap((out) => Effect.andThen(syncOutputs(out, bundle, manifests), run(['claude', 'plugin', 'validate', out]))),
                                Effect.asVoid,
                                Effect.runPromiseWith(services),
                            );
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
