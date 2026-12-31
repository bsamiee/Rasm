import { builtinModules } from 'node:module';
import { dirname, join, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream } from '@exodus/bytes/encoding-lite.js';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { macros } from '@rasm/vite/macros';
import { nxTask } from '@rasm/vite/nx-task';
import { workspace } from '@rasm/vite/workspace';
import { Array, Cause, Effect, type FileSystem, type Path, Record, String, Struct } from 'effect';
import { defaultClientConditions, defaultServerConditions, mergeConfig, normalizePath, type Plugin, searchForWorkspaceRoot, type UserConfig } from 'vite';
import { UxpManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const ENCODING_EXPORTS = Struct.keys({ TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream });
const ENCODINGS = { lite: import.meta.resolve('@exodus/bytes/encoding-lite.js'), full: import.meta.resolve('@exodus/bytes/encoding.js') };
const HOST_MODULE = /^adobe:/v;
const NODE_BUILTIN = new RegExp(`^(?:node:.+|${builtinModules.map(RegExp.escape).join('|')})$`, 'u');

// --- [COMPOSITION] ---------------------------------------------------------------------

const uxpVite = ({
    link,
    watch = [],
    mark = fileURLToPath(import.meta.resolve('#/mark.svg')),
    encodings = 'lite',
}: { readonly link?: URL | Effect.Effect<URL, Error, FileSystem.FileSystem | Path.Path> | undefined; readonly watch?: readonly URL[] | undefined; readonly mark?: string | undefined; readonly encodings?: keyof typeof ENCODINGS | undefined } = {}): Plugin[] => {
    const watched = watch.map((file) => fileURLToPath(file));
    const encoding = fileURLToPath(ENCODINGS[encodings]);
    return [
        buildDefaults(),
        workspace(),
        macros(),
        nxTask({ inputs: watched.map((file) => ({ fileset: `{workspaceRoot}/${normalizePath(relative(searchForWorkspaceRoot(dirname(file)), file))}` })) }),
        {
            name: '@rasm/uxp/vite.node',
            sharedDuringBuild: true,
            config(config) {
                const defaults = {
                    ...(config.input === undefined && { input: resolve(config.root ?? '.', 'main.ts') }),
                    build: {
                        ssr: true,
                        sourcemap: true,
                        ...(config.build?.target === undefined && { target: Record.collect(UxpManifest.engine, (browser, version) => `${browser}${version}`) }),
                        rolldownOptions: {
                            platform: 'neutral',
                            transform: { inject: Record.fromIterableWith(ENCODING_EXPORTS, (name): readonly [string, [string, string]] => [name, [encoding, name]]) },
                            output: { format: 'cjs', entryFileNames: '[name].js', paths: String.replace(HOST_MODULE, ''), codeSplitting: false, ...(config.build?.minify === undefined && { minify: { mangle: false } }) },
                        },
                    },
                    environments: { ssr: { resolve: { noExternal: true, builtins: [HOST_MODULE], conditions: Array.intersection(defaultServerConditions, defaultClientConditions) } } },
                } satisfies UserConfig;
                Object.assign(config, mergeConfig(defaults, config));
            },
            buildStart() {
                [join(this.environment.config.root, UxpManifest.file), ...watched].forEach((file) => {
                    this.addWatchFile(file);
                });
            },
            resolveId: {
                order: 'pre',
                filter: { id: NODE_BUILTIN },
                handler(id, importer) {
                    return this.error(`${importer ?? id} imports ${id}, a Node builtin the UXP host lacks`);
                },
            },
            generateBundle(_, bundle) {
                return Effect.gen({ self: this }, function* () {
                    const { fileName } = yield* Effect.fromOption(
                        Array.findFirst(Record.values(bundle), (chunk) => chunk.type === 'chunk' && chunk.isEntry),
                        () => new Cause.NoSuchElementError('UXP bundle emits no entry chunk'),
                    );
                    const { emitManifest } = yield* Effect.promise(() => import('#/emit-manifest.node'));
                    yield* emitManifest(this, { root: this.environment.config.root, main: fileName, mark, link: link instanceof URL ? Effect.succeed(link) : link });
                }).pipe(Effect.runPromise);
            },
        },
    ];
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { uxpVite };
