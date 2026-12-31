import { createRequire } from 'node:module';
import { dirname, isAbsolute, join, posix } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { runProcess } from '@rasm/process/run';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { emitFiles } from '@rasm/vite/emit-files';
import { nxTask } from '@rasm/vite/nx-task';
import { workspace } from '@rasm/vite/workspace';
import { exactRegex } from '@rolldown/pluginutils';
import { Array, Effect, FileSystem, Function, Record, Schema } from 'effect';
import { build, mergeConfig, normalizePath, type Plugin, type UserConfig } from 'vite';
import { PluginLayout } from '#/plugin/layout';

// --- [VALUES] --------------------------------------------------------------------------

const HOOKS = posix.dirname(PluginLayout.hooks);
const PACKAGE = 'package.json';
const SHELL_PARSERS = { 'sh-syntax': 'lib/common.js', 'sh-syntax/sync': 'lib/sync/processor.js' };

// --- [TYPES] ---------------------------------------------------------------------------

const HooksManifest = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ modules: Schema.Tuple([Schema.NonEmptyString]) }), [Schema.JsonObject]));

// --- [OPERATIONS] ----------------------------------------------------------------------

const { resolve } = createRequire(import.meta.url);

const encodeHooks = Schema.encodeEffect(HooksManifest);

const read = <A>(file: string, content: Schema.Codec<A, string>) => {
    const decode = Schema.decodeEffect(content);
    return (root: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, file))).pipe(Effect.flatMap(decode));
};

const readHooks = read(PluginLayout.hooks, HooksManifest);
const readPlugin = read(PluginLayout.manifest, Schema.fromJsonString(Schema.Struct({ types: Schema.optionalKey(Schema.NonEmptyString) })));
const readPackage = read(PACKAGE, Schema.fromJsonString(Schema.Struct({ files: Schema.String.pipe(Schema.Array, Schema.optionalKey) })));

const readFiles = (root: string) =>
    readPackage(root).pipe(
        Effect.map((manifest) => manifest.files ?? []),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])),
    );

const readEntries = (root: string) =>
    readHooks(root).pipe(
        Effect.map(({ modules }) => modules.map((module) => posix.join(HOOKS, module))),
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])),
        Effect.zipWith(readFiles(root), (modules, packed) => [...modules, ...packed]),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const modVite = Object.assign(
    (): Plugin[] => [
        buildDefaults(),
        workspace(),
        nxTask({ inputs: [{ runtime: 'claude --version' }] }),
        emitFiles({ files: (root) => Effect.zipWith(readPlugin(root), readFiles(root), ({ types }, packed) => [[PluginLayout.manifest], Array.fromNullishOr(types).map(posix.normalize), packed].filter(Array.isReadonlyArrayNonEmpty).map((include) => ({ include }))) }),
        {
            name: '@rasm/claude-mods/plugin/vite.node',
            sharedDuringBuild: true,
            config(config) {
                const parser = dirname(resolve('sh-syntax/package.json'));
                const defaults = {
                    ...(config.input === undefined && { input: [] }),
                    build: {
                        ...(config.build?.target === undefined && { target: 'esnext' }),
                        assetsInlineLimit: 0,
                        chunkSizeWarningLimit: Number.POSITIVE_INFINITY,
                        reportCompressedSize: false,
                        rolldownOptions: { external: [PluginLayout.module], output: { chunkFileNames: posix.join(HOOKS, '[name]-[hash].js'), topLevelVar: false, ...(config.build?.minify === undefined && { minify: { compress: false, mangle: false, codegen: { removeWhitespace: true } } }) } },
                    },
                    experimental: { renderBuiltUrl: Function.identity },
                    oxc: { jsx: { runtime: 'classic', pragma: 'h', pragmaFrag: 'Fragment', development: false } },
                    resolve: { alias: Record.collect(SHELL_PARSERS, (specifier, file) => ({ find: exactRegex(specifier), replacement: join(parser, file) })) },
                } satisfies UserConfig;
                Object.assign(config, mergeConfig(defaults, config));
            },
            buildStart() {
                const { root } = this.environment.config;
                [PluginLayout.hooks, PACKAGE].forEach((file) => {
                    this.addWatchFile(join(root, file));
                });
                return Effect.gen({ self: this }, function* () {
                    const hooks = yield* readHooks(root);
                    const [module] = hooks.modules;
                    const { dir, name } = posix.parse(module);
                    const entry = posix.format({ dir, name, ext: '.js' });
                    this.emitFile({ type: 'chunk', id: join(root, HOOKS, module), fileName: posix.join(HOOKS, entry), preserveSignature: 'strict' });
                    this.emitFile({ type: 'asset', fileName: PluginLayout.hooks, source: yield* encodeHooks({ ...hooks, modules: [entry] }) });
                }).pipe(Effect.provide(layer), Effect.runPromise);
            },
            outputOptions(options) {
                const { root } = this.environment.config;
                const groups = [
                    { name: (id: string) => posix.basename(id.split('?', 1)[0] ?? id), test: /\.json(?:\?|$)/v, priority: 1 },
                    { name: 'library', test: (id: string) => !id.startsWith(`${root}/`) },
                ];
                return { ...options, codeSplitting: options.codeSplitting ?? { groups } };
            },
            generateBundle(_, bundle) {
                const detached = normalizePath(resolve('@rasm/process/detached'));
                const { root, mode } = this.environment.config;
                return Record.values(bundle).some((file) => file.type === 'chunk' && file.moduleIds.includes(detached))
                    ? Effect.gen({ self: this }, function* () {
                          const manifest = resolve('@rasm/process/package.json');
                          this.addWatchFile(manifest);
                          const outputs = yield* Effect.promise(() =>
                              build({
                                  root,
                                  mode,
                                  configFile: false,
                                  logLevel: 'warn',
                                  plugins: [buildDefaults(), workspace()],
                                  environments: { ssr: { resolve: { noExternal: true } } },
                                  build: { ssr: createRequire(manifest).resolve('#/supervisor.node'), target: 'esnext', write: false, minify: true, rolldownOptions: { output: { codeSplitting: false } } },
                              }),
                          );
                          const {
                              output: [chunk],
                          } = yield* Effect.fromOption(Array.findFirst(Array.ensure(outputs), (result) => 'output' in result));
                          chunk.moduleIds.filter(isAbsolute).forEach((file) => this.addWatchFile(file));
                          this.emitFile({ type: 'asset', fileName: PluginLayout.supervisor, source: chunk.code });
                      }).pipe(Effect.runPromise)
                    : undefined;
            },
            writeBundle({ dir }) {
                return Effect.fromNullishOr(dir).pipe(
                    Effect.flatMap((outDir) => runProcess(['claude', 'plugin', 'validate', '--strict', outDir])),
                    Effect.asVoid,
                    Effect.provide(layer),
                    Effect.runPromise,
                );
            },
        },
    ],
    { readEntries },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { modVite };
