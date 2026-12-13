import { dirname, join, posix, resolve, sep } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { run } from '@rasm/process/child/run';
import { systemError } from '@rasm/process/posix/errno';
import { checks } from '@rasm/vite/checks';
import { emitFiles } from '@rasm/vite/emit-files';
import { Array, ByteSize, Effect, FileSystem, Option, Path, Predicate, Record, Schema } from 'effect';
import { normalizePath, type UserConfig } from 'vite';
import { Mod } from '#/plugin/mod';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NAME = '@rasm/claude-harness/plugin/vite.node';
const SHELL: Record.ReadonlyRecord<string, { readonly file: string; readonly parser: boolean }> = {
    'sh-syntax': { file: 'lib/common.js', parser: false },
    'sh-syntax/sync': { file: 'lib/sync/processor.js', parser: true },
};

// --- [MODELS] --------------------------------------------------------------------------

const HooksManifestJson = Schema.StructWithRest(Schema.Struct({ modules: Schema.NonEmptyArray(Schema.NonEmptyString) }), [Schema.Record(Schema.String, Schema.Unknown)]);
const HooksManifest = Schema.fromJsonString(HooksManifestJson);
const HooksImport = Schema.Struct({ default: HooksManifestJson });
const PluginManifest = Schema.fromJsonString(Schema.Struct({ types: Schema.optionalKey(Schema.NonEmptyString) }));
const PackageManifest = Schema.fromJsonString(Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey) }));
const decodeHooksImport = Schema.decodeUnknownEffect(HooksImport);
const decodeHooksManifest = Schema.decodeEffect(HooksManifest);
const encodeHooksManifest = Schema.encodeEffect(HooksManifest);
const decodePluginManifest = Schema.decodeEffect(PluginManifest);
const decodePackageManifest = Schema.decodeEffect(PackageManifest);

// --- [OPERATIONS] ----------------------------------------------------------------------

const stem = (module: string) => posix.join(posix.dirname(module), posix.parse(module).name);
const modules = (root: string) => {
    const file = join(root, Mod.hooks);
    return Effect.tryPromise({
        try: (): Promise<unknown> => import(pathToFileURL(file).href, { with: { type: 'json' } }),
        catch: (cause) =>
            systemError({
                module: 'FileSystem',
                method: 'import',
                pathOrDescriptor: file,
                cause,
                ...(Predicate.hasProperty(cause, 'code') && (cause.code === 'ERR_MODULE_NOT_FOUND' || cause.code === 'MODULE_NOT_FOUND' || cause.code === 'ENOENT') ? { code: 'ENOENT' as const } : {}),
            }),
    }).pipe(
        Effect.flatMap(decodeHooksImport),
        Effect.map(({ default: manifest }) => Record.fromIterableWith(manifest.modules, (module) => [stem(module), join(root, posix.dirname(Mod.hooks), module)])),
    );
};
const files = (root: string) =>
    Effect.flatMap(FileSystem.FileSystem, (fs) => fs.readFileString(join(root, 'package.json'))).pipe(
        Effect.flatMap(decodePackageManifest),
        Effect.map((manifest) => manifest.files ?? Array.empty<string>()),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const claudeCodePlugin = Object.assign(
    (): UserConfig => ({
        plugins: [
            checks(),
            {
                name: NAME,
                sharedDuringBuild: true,
                config: ({ root = '.' }) =>
                    modules(resolve(root)).pipe(
                        Effect.map(
                            (entry) =>
                                ({
                                    build: {
                                        lib: { entry, formats: ['es'] },
                                        target: 'esnext',
                                        rolldownOptions: {
                                            external: [Mod.module],
                                            output: {
                                                entryFileNames: posix.join(posix.dirname(Mod.hooks), '[name].js'),
                                                chunkFileNames: posix.join(posix.dirname(Mod.hooks), '[name]-[hash].js'),
                                                codeSplitting: {
                                                    groups: [
                                                        {
                                                            name: (id) => {
                                                                const query = id.indexOf('?');
                                                                return posix.basename(id.slice(0, query === -1 ? undefined : query));
                                                            },
                                                            test: /\.json(?:\?|$)/u,
                                                            priority: 1,
                                                        },
                                                        { name: 'library', test: new RegExp(`^(?!${RegExp.escape(join(resolve(root), sep))})`, 'u') },
                                                    ],
                                                },
                                                minify: { compress: false, mangle: false, codegen: { removeWhitespace: true } },
                                                topLevelVar: false,
                                            },
                                        },
                                    },
                                }) satisfies UserConfig,
                        ),
                        Effect.runPromise,
                    ),
                configResolved({ root, configFileDependencies }) {
                    configFileDependencies.push(normalizePath(join(root, Mod.hooks)));
                },
                buildStart() {
                    const { root } = this.environment.config;
                    const read = (file: string) => Effect.sync(() => this.addWatchFile(file)).pipe(Effect.andThen(Effect.flatMap(FileSystem.FileSystem, (fs) => fs.readFileString(file))));
                    return Effect.gen({ self: this }, function* () {
                        const path = yield* Path.Path;
                        const [hooks, manifest] = yield* Effect.all([read(join(root, Mod.hooks)).pipe(Effect.flatMap(decodeHooksManifest)), read(join(root, Mod.manifest))], { concurrency: 'unbounded' });
                        const { types } = yield* decodePluginManifest(manifest);
                        const contract = yield* Effect.forEach(Option.fromUndefinedOr(types).pipe(Option.toArray), (declared) =>
                            path.resolveWithin(root, declared).pipe(
                                Option.getOrElse(() => this.error(`types ${declared} resolves outside the plugin root ${root}`)),
                                read,
                                Effect.map((source) => [posix.normalize(declared), source] as const),
                            ),
                        );
                        const assets = {
                            [Mod.hooks]: yield* encodeHooksManifest({ ...hooks, modules: Array.map(hooks.modules, (module) => `./${stem(module)}.js`) }),
                            [Mod.manifest]: manifest,
                            ...Record.fromEntries(contract),
                        };
                        Record.toEntries(assets).forEach(([fileName, source]) => {
                            this.emitFile({ type: 'asset', fileName, source });
                        });
                        yield* Effect.sync(() => this.addWatchFile(join(root, 'package.json')));
                        yield* emitFiles(this, { root, include: yield* files(root) });
                    }).pipe(Effect.provide(layer), Effect.runPromise);
                },
                resolveId: {
                    order: 'pre',
                    filter: { id: new RegExp(`^(?:${Record.keys(SHELL).map(RegExp.escape).join('|')})$`, 'u') },
                    handler(source, importer) {
                        return Option.match(Record.get(SHELL, source), {
                            onNone: () => null,
                            onSome: ({ file, parser }) => this.resolve('sh-syntax/main.wasm', importer).then((wasm) => wasm && { id: join(dirname(wasm.id), file), meta: parser ? { [NAME]: wasm.id } : {} }),
                        });
                    },
                },
                generateBundle(_, bundle) {
                    const parsers = new Set(
                        Record.values(bundle)
                            .flatMap((file) => (file.type === 'chunk' ? file.moduleIds : []))
                            .map((id): unknown => this.getModuleInfo(id)?.meta[NAME])
                            .filter(Predicate.isString),
                    );
                    return Effect.forEach(
                        parsers,
                        (file) =>
                            Effect.flatMap(FileSystem.FileSystem, (fs) => fs.readFile(file)).pipe(
                                Effect.map((source) => ({ source, size: ByteSize.bytes(source.byteLength) })),
                                Effect.filterOrElse(
                                    ({ size }) => ByteSize.isLessThanOrEqualTo(size, Mod.limits.compile),
                                    ({ size }) => Effect.sync(() => this.error(`${Mod.parser} is ${ByteSize.format(size)}, over the ${ByteSize.format(Mod.limits.compile)} limit`)),
                                ),
                                Effect.map(({ source }) => this.emitFile({ type: 'asset', fileName: Mod.parser, source })),
                            ),
                        { concurrency: 'unbounded', discard: true },
                    ).pipe(Effect.provide(layer), Effect.runPromise);
                },
                writeBundle({ dir }) {
                    return Effect.fromNullishOr(dir).pipe(
                        Effect.flatMap((outDir) => run(['claude', 'plugin', 'validate', outDir])),
                        Effect.asVoid,
                        Effect.provide(layer),
                        Effect.runPromise,
                    );
                },
            },
        ],
    }),
    { modules, files },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { claudeCodePlugin };
