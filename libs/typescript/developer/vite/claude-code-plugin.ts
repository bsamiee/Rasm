import { Buffer } from 'node:buffer';
import { readFile } from 'node:fs/promises';
import { basename, dirname, join, posix, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { Array, Cause, Effect, FileSystem, Path, PathFilter, Predicate, Record, Schema } from 'effect';
import { normalizePath, type Rolldown, type UserConfig, type UserConfigFnPromise } from 'vite';
import { checks } from '#/checks';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOOKS = 'hooks';
const LIMITS = { module: 1_048_576, wasm: 67_108_864 } as const;
const NAME = '@rasm/vite/claude-code-plugin';
const MANIFESTS = { hooks: `${HOOKS}/hooks.json`, plugin: '.claude-plugin/plugin.json' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const HooksManifest = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ modules: Schema.NonEmptyArray(Schema.NonEmptyString) }), [Schema.Record(Schema.String, Schema.Unknown)]));
const PluginManifest = Schema.fromJsonString(Schema.Struct({ types: Schema.optionalKey(Schema.NonEmptyString) }));
const PackageManifest = Schema.fromJsonString(Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const moduleStem = (module: string) => posix.join(posix.dirname(module), posix.parse(module).name);

const loadNodeServices = () => Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @effect/platform-node/NodeServices') });

const emitWatchedAssets = (ctx: Pick<Rolldown.PluginContext, 'addWatchFile' | 'emitFile'>, assets: readonly { readonly fileName: string; readonly originalFileName: string; readonly source: Uint8Array }[]) => {
    assets.forEach((asset) => {
        ctx.addWatchFile(asset.originalFileName);
        ctx.emitFile({ type: 'asset', ...asset });
    });
};

const collectPackageAssets = Effect.fnUntraced(function* (directory: string) {
    const fs = yield* FileSystem.FileSystem;
    const { files = [] } = yield* fs.readFileString(join(directory, 'package.json')).pipe(
        Effect.flatMap(Schema.decodeEffect(PackageManifest)),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed({ files: undefined })),
    );
    const found = files.length === 0 ? [] : yield* fs.glob(PathFilter.select([...files, PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })]), { root: directory });
    return yield* Effect.forEach(
        found,
        (fileName) => {
            const originalFileName = join(directory, fileName);
            return Effect.map(fs.readFile(originalFileName), (source) => ({ fileName: normalizePath(fileName), originalFileName, source }));
        },
        { concurrency: 'unbounded' },
    );
});

const syncOutputs = Effect.fnUntraced(function* (directory: string, hooksPath: string, outDir: string, bundle: Readonly<Record<string, unknown>>) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const [hooks, plugin] = yield* Effect.all([Effect.flatMap(fs.readFileString(hooksPath), Schema.decodeEffect(HooksManifest)), fs.readFileString(join(directory, MANIFESTS.plugin))], { concurrency: 'unbounded' });
    const { types } = yield* Schema.decodeEffect(PluginManifest)(plugin);
    const contract = types === undefined ? {} : { [posix.normalize(types)]: yield* Effect.fromOption(path.resolveWithin(directory, types), () => new Cause.IllegalArgumentError(`types path escapes plugin root: ${types}`)).pipe(Effect.flatMap(fs.readFileString)) };
    const manifests: Readonly<Record<string, string>> = {
        [MANIFESTS.hooks]: yield* Schema.encodeEffect(HooksManifest)({ ...hooks, modules: Array.map(hooks.modules, (module) => `./${moduleStem(module)}.js`) }),
        [MANIFESTS.plugin]: plugin,
        ...contract,
    };
    yield* Effect.forEach(
        Record.toEntries(manifests),
        ([file, source]) => {
            const target = join(outDir, file);
            return fs.readFileString(target).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined),
                Effect.flatMap((held) => (held === source ? Effect.void : Effect.andThen(fs.makeDirectory(dirname(target), { recursive: true }), fs.writeFileString(target, source)))),
            );
        },
        { concurrency: 'unbounded', discard: true },
    );
    const kept = [...Object.keys(bundle), ...Object.keys(manifests)];
    const stale = (yield* fs.readDirectory(join(outDir, HOOKS))).map((name) => posix.join(HOOKS, name)).filter((file) => !kept.some((entry) => entry === file || entry.startsWith(`${file}/`)));
    yield* Effect.forEach(stale, (file) => fs.remove(join(outDir, file), { recursive: true }), { concurrency: 'unbounded', discard: true });
});

const createPluginConfig = (root: string, hooksPath: string, modules: Array.NonEmptyReadonlyArray<string>): UserConfig => ({
    build: {
        emptyOutDir: false,
        lib: { entry: Record.fromEntries(modules.map((module) => [moduleStem(module), join(root, HOOKS, module)] as const)), formats: ['es'] },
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
            configResolved(config) {
                const dependency = normalizePath(hooksPath);
                if (!config.configFileDependencies.includes(dependency)) {
                    config.configFileDependencies.push(dependency);
                }
            },
            buildStart() {
                this.addWatchFile(hooksPath);
                this.addWatchFile(join(root, MANIFESTS.plugin));
                this.addWatchFile(join(root, 'package.json'));
                return Effect.gen({ self: this }, function* () {
                    const { layer } = yield* loadNodeServices();
                    emitWatchedAssets(this, yield* collectPackageAssets(root).pipe(Effect.provide(layer)));
                }).pipe(Effect.runPromise);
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
                const chunks = Object.values(bundle).filter((file) => file.type === 'chunk');
                const wasmPaths = new Set(
                    chunks
                        .values()
                        .flatMap(({ moduleIds }) => moduleIds)
                        .map((id): unknown => this.getModuleInfo(id)?.meta[NAME])
                        .filter(Predicate.isString),
                );
                return Effect.gen({ self: this }, function* () {
                    const wasmAssets = yield* Effect.forEach(
                        wasmPaths,
                        (wasmPath) => Effect.tryPromise({ try: () => readFile(wasmPath), catch: (cause) => new Cause.UnknownError(cause, `failed to read ${wasmPath}`) }).pipe(Effect.map((source) => ({ fileName: posix.join(HOOKS, basename(wasmPath)), originalFileName: wasmPath, source }))),
                        { concurrency: 'unbounded' },
                    );
                    emitWatchedAssets(this, wasmAssets);
                    const overLimit = [...chunks.map(({ fileName, code }) => ({ fileName, bytes: Buffer.byteLength(code), limit: LIMITS.module })), ...wasmAssets.map(({ fileName, source }) => ({ fileName, bytes: source.byteLength, limit: LIMITS.wasm }))]
                        .filter(({ bytes, limit }) => bytes > limit)
                        .map(({ fileName, bytes, limit }) => `  ${fileName}: ${bytes} bytes, limit ${limit}`);
                    if (overLimit.length > 0) {
                        this.error(['files over the Claude Code read limit', ...overLimit].join('\n'));
                    }
                }).pipe(Effect.runPromise);
            },
            writeBundle({ dir }, bundle) {
                return Effect.gen(function* () {
                    const outDir = dir ?? (yield* new Cause.IllegalArgumentError(`${NAME}: writeBundle requires an output directory`));
                    const [{ layer }, { run }] = yield* Effect.all([loadNodeServices(), Effect.tryPromise({ try: () => import('@rasm/process/run'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/process/run') })], { concurrency: 'unbounded' });
                    yield* Effect.andThen(syncOutputs(root, hooksPath, outDir, bundle), run(['claude', 'plugin', 'validate', outDir])).pipe(Effect.provide(layer));
                }).pipe(Effect.runPromise);
            },
        },
    ],
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const claudeCodePlugin = (directory: string): UserConfigFnPromise =>
    Effect.fnUntraced(function* () {
        const root = resolve(directory);
        const hooksPath = fileURLToPath(import.meta.resolve(pathToFileURL(join(root, MANIFESTS.hooks)).href));
        const { modules } = yield* Effect.tryPromise({ try: () => readFile(hooksPath, 'utf-8'), catch: (cause) => new Cause.UnknownError(cause, `failed to read ${hooksPath}`) }).pipe(Effect.flatMap(Schema.decodeEffect(HooksManifest)));
        return createPluginConfig(root, hooksPath, modules);
    }, Effect.runPromise);

// --- [EXPORTS] -------------------------------------------------------------------------

export { claudeCodePlugin };
