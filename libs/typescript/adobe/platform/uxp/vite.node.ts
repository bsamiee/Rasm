import { builtinModules, isBuiltin } from 'node:module';
import { dirname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream } from '@exodus/bytes/encoding-lite.js';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { macros } from '@rasm/vite/macros';
import { nxTask } from '@rasm/vite/nx-task';
import { workspace } from '@rasm/vite/workspace';
import { Array, Cause, Effect, type FileSystem, type Path, Record, String } from 'effect';
import { defaultClientConditions, defaultServerConditions, normalizePath, type Plugin, searchForWorkspaceRoot, type UserConfig } from 'vite';
import { UxpManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const ENCODING_EXPORTS = ['TextDecoder', 'TextDecoderStream', 'TextEncoder', 'TextEncoderStream'] as const satisfies readonly (keyof {
    readonly TextDecoder: typeof TextDecoder;
    readonly TextDecoderStream: typeof TextDecoderStream;
    readonly TextEncoder: typeof TextEncoder;
    readonly TextEncoderStream: typeof TextEncoderStream;
})[];
const ENCODINGS = { lite: import.meta.resolve('@exodus/bytes/encoding-lite.js'), full: import.meta.resolve('@exodus/bytes/encoding.js') };
const HOST_MODULE = /^adobe:/v;
const NODE_BUILTIN = new RegExp(
    `^(?:node:|(?:${builtinModules
        .filter((name) => !name.startsWith('node:'))
        .map(RegExp.escape)
        .join('|')})(?:/|$))`,
    'u',
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const uxpVite = ({
    link,
    watch = [],
    mark = fileURLToPath(import.meta.resolve('#/mark.svg')),
    encodings = 'lite',
}: { readonly link?: URL | Effect.Effect<URL, Error, FileSystem.FileSystem | Path.Path> | undefined; readonly watch?: readonly URL[] | undefined; readonly mark?: string | undefined; readonly encodings?: keyof typeof ENCODINGS | undefined } = {}): UserConfig => {
    const watched = watch.map((file) => fileURLToPath(file));
    const encoding = fileURLToPath(ENCODINGS[encodings]);
    return {
        build: {
            ssr: 'main.ts',
            sourcemap: true,
            target: Record.collect(UxpManifest.engine, (browser, version) => `${browser}${version}`),
            rolldownOptions: {
                platform: 'neutral',
                transform: { inject: Record.fromIterableWith(ENCODING_EXPORTS, (name): readonly [string, [string, string]] => [name, [encoding, name]]) },
                output: { format: 'cjs', entryFileNames: '[name].js', paths: String.replace(HOST_MODULE, ''), codeSplitting: false, minify: { mangle: false } },
            },
        },
        environments: { ssr: { resolve: { noExternal: true, builtins: [HOST_MODULE], conditions: Array.intersection(defaultServerConditions, defaultClientConditions) } } },
        plugins: [
            buildDefaults(),
            workspace(),
            macros(),
            nxTask({ inputs: watched.map((file) => ({ fileset: `{workspaceRoot}/${normalizePath(relative(searchForWorkspaceRoot(dirname(file)), file))}` })) }),
            {
                name: 'uxp',
                sharedDuringBuild: true,
                buildStart() {
                    [join(this.environment.config.root, UxpManifest.file), ...watched].forEach((file) => {
                        this.addWatchFile(file);
                    });
                },
                resolveId: {
                    order: 'pre',
                    filter: { id: NODE_BUILTIN },
                    handler(id, importer) {
                        return isBuiltin(id) ? this.error(`${importer ?? id} imports ${id}, a Node builtin the UXP host lacks`) : undefined;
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
            } satisfies Plugin,
        ],
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { uxpVite };
