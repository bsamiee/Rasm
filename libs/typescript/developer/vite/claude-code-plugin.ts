import { Buffer } from 'node:buffer';
import { glob } from 'node:fs/promises';
import { basename, dirname, join, posix, relative } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { checks } from '#/checks';
import { Array, Effect, FileSystem, Option, Record, Schema } from 'effect';
import { normalizePath, type UserConfig, type UserConfigFnPromise } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOOKS = 'hooks';
const LIMITS = { module: 1_048_576, wasm: 67_108_864 } as const;
const NAME = '@rasm/vite/claude-code-plugin';
const MANIFESTS = { hooks: `${HOOKS}/hooks.json`, plugin: '.claude-plugin/plugin.json', package: 'package.json' } as const;
const SHELL = {
    wasm: 'sh-syntax/main.wasm',
    loader: 'sh-syntax/sync',
    entries: Record.fromEntries([
        ['sh-syntax', 'lib/common.js'],
        ['sh-syntax/sync', 'lib/sync/processor.js'],
    ]),
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const Hooks = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ modules: Schema.NonEmptyArray(Schema.String) }), [Schema.Record(Schema.String, Schema.Unknown)])).annotate({
    description: 'The hooks/hooks.json of a Claude Code plugin, each module a hooks module source file relative to its folder',
});
const Plugin = Schema.fromJsonString(Schema.Struct({ types: Schema.optionalKey(Schema.String) })).annotate({
    description: 'The .claude-plugin/plugin.json of a Claude Code plugin, its types contract a declaration file relative to the plugin folder',
});
const Package = Schema.fromJsonString(Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey) })).annotate({
    description: 'The package.json of a Claude Code plugin, its files globs naming plugin files the bundle copies beside its hooks (skills, agents, scripts)',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const settle = Effect.fnUntraced(function* (out: string, bundle: Readonly<Record<string, unknown>>, manifests: Readonly<Record<string, string>>) {
    const fs = yield* FileSystem.FileSystem;
    const changed = yield* Effect.filter(Record.toEntries(manifests), ([file, source]) => Effect.map(Effect.option(fs.readFileString(join(out, file))), (held) => !Option.contains(held, source)));
    yield* Effect.forEach(changed, ([file, source]) => Effect.andThen(fs.makeDirectory(dirname(join(out, file)), { recursive: true }), fs.writeFileString(join(out, file), source)), { discard: true });
    const stale = (yield* fs.readDirectory(join(out, HOOKS))).map((name) => posix.join(HOOKS, name)).filter((file) => !Record.has(bundle, file) && !Record.has(manifests, file));
    yield* Effect.forEach(stale, (file) => fs.remove(join(out, file)), { discard: true });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const claudeCodePlugin = (directory: string): UserConfigFnPromise =>
    Effect.fnUntraced(
        function* () {
            const [fs, services] = yield* Effect.all([FileSystem.FileSystem, Effect.context<FileSystem.FileSystem>()]);
            const [hooks, plugin, { files = [] }] = yield* Effect.all([
                Effect.flatMap(fs.readFileString(join(directory, MANIFESTS.hooks)), Schema.decodeEffect(Hooks)),
                fs.readFileString(join(directory, MANIFESTS.plugin)),
                Effect.flatMap(fs.readFileString(join(directory, MANIFESTS.package)), Schema.decodeEffect(Package)),
            ]);
            const { types } = yield* Schema.decodeEffect(Plugin)(plugin);
            const found = yield* Effect.promise(() => globalThis.Array.fromAsync(glob(files, { cwd: directory, withFileTypes: true })));
            const copied = yield* Effect.forEach(
                found.filter((entry) => entry.isFile()).map((entry) => join(entry.parentPath, entry.name)),
                (path) => Effect.map(fs.readFile(path), (source) => ({ type: 'asset' as const, fileName: normalizePath(relative(directory, path)), source })),
            );
            const contract = yield* Effect.forEach(Option.toArray(Option.fromUndefinedOr(types)), (path) => Effect.map(fs.readFileString(join(directory, path)), (source) => [posix.normalize(path), source] as const));
            const names = Array.map(hooks.modules, (module) => posix.join(posix.dirname(module), posix.parse(module).name));
            const manifests = { [MANIFESTS.hooks]: yield* Schema.encodeEffect(Hooks)({ ...hooks, modules: Array.map(names, (name) => `./${name}.js`) }), [MANIFESTS.plugin]: plugin, ...Record.fromEntries(contract) };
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
                            handler(source, importer) {
                                return Option.match(Record.get(SHELL.entries, source), {
                                    onNone: () => undefined,
                                    onSome: (file) => this.resolve(SHELL.wasm, importer).then((wasm) => wasm && { id: join(dirname(wasm.id), file), meta: source === SHELL.loader ? { [NAME]: wasm.id } : {} }),
                                });
                            },
                        },
                        generateBundle(_, bundle) {
                            const chunks = Object.values(bundle).filter((file) => file.type === 'chunk');
                            const wasm = new Set(chunks.flatMap(({ moduleIds }) => moduleIds).flatMap((id) => Option.toArray(Schema.decodeUnknownOption(Schema.String)(this.getModuleInfo(id)?.meta[NAME]))));
                            const assets = Effect.forEach(wasm, (path) => Effect.map(fs.readFile(path), (source) => ({ type: 'asset' as const, fileName: posix.join(HOOKS, basename(path)), source })));
                            return Effect.runPromiseWith(services)(assets).then((emitted) => {
                                const over = [...chunks.map(({ fileName, code }) => ({ fileName, bytes: Buffer.byteLength(code), limit: LIMITS.module })), ...emitted.map(({ fileName, source }) => ({ fileName, bytes: source.byteLength, limit: LIMITS.wasm }))].filter(({ bytes, limit }) => bytes > limit);
                                [...emitted, ...copied].forEach((asset) => {
                                    this.emitFile(asset);
                                });
                                return over.length === 0 ? undefined : this.error(['files over the Claude Code read limit', ...over.map(({ fileName, bytes, limit }) => `  ${fileName}: ${bytes} bytes, limit ${limit}`)].join('\n'));
                            });
                        },
                        writeBundle({ dir }, bundle) {
                            return Effect.runPromiseWith(services)(Effect.flatMap(Effect.fromNullishOr(dir), (out) => settle(out, bundle, manifests)));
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
