import { builtinModules, isBuiltin } from 'node:module';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream } from '@exodus/bytes/encoding-lite.js';
import { checks } from '@rasm/vite/checks';
import { Array, Cause, Effect, FileSystem, Layer, Path, Record, Result, Schema, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Url } from 'effect/http';
import type { JSONPath } from 'jsonc-parser';
import Macros from 'unplugin-macros/vite';
import { defaultClientConditions, defaultServerConditions, type Plugin, type UserConfig, withFilter } from 'vite';
import { UxpManifest } from '#/manifest.shared';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOST_MODULE = /^adobe:/u;
const NODE_BUILTIN = new RegExp(
    `^(?:node:|(?:${builtinModules
        .filter((name) => !name.startsWith('node:'))
        .map(RegExp.escape)
        .join('|')})(?:/|$))`,
    'u',
);
const MACRO_IMPORT = /(?:^|[^\w$])['"]?type['"]?\s*:\s*['"]macro['"]/u;
const SCALES = [1, 2];
const ENCODING_EXPORTS = ['TextDecoder', 'TextDecoderStream', 'TextEncoder', 'TextEncoderStream'] as const satisfies readonly (keyof {
    readonly TextDecoder: typeof TextDecoder;
    readonly TextDecoderStream: typeof TextDecoderStream;
    readonly TextEncoder: typeof TextEncoder;
    readonly TextEncoderStream: typeof TextEncoderStream;
})[];
const ENCODING_INJECT = Record.fromIterableWith(ENCODING_EXPORTS, (name: (typeof ENCODING_EXPORTS)[number]): readonly [string, [string, string]] => [name, [fileURLToPath(import.meta.resolve('@exodus/bytes/encoding-lite.js')), name]]);
const TONES = Array.groupBy(Struct.keys(UxpManifest.themes), (theme): string => UxpManifest.themes[theme]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const uxpConfig = ({ link, mark = fileURLToPath(import.meta.resolve('#/icons/mark.svg')) }: { readonly link?: URL | undefined; readonly mark?: string | undefined } = {}): UserConfig => {
    const linkEdits: readonly (readonly [JSONPath, unknown])[] =
        link === undefined
            ? []
            : [
                  [['host', 'data', 'loadEvent'], 'startup'],
                  [['requiredPermissions', 'network', 'domains'], [Url.setProtocol(link, link.protocol === 'https:' || link.protocol === 'wss:' ? 'wss:' : 'ws:').origin]],
              ];
    return {
        build: {
            ssr: 'main.ts',
            sourcemap: true,
            target: Record.collect(UxpManifest.engine, (browser, version) => `${browser}${version}`),
            rolldownOptions: {
                platform: 'neutral',
                transform: { inject: ENCODING_INJECT },
                output: { format: 'cjs', entryFileNames: '[name].js', paths: String.replace(HOST_MODULE, ''), codeSplitting: false, minify: { mangle: false } },
            },
        },
        environments: { ssr: { resolve: { noExternal: true, builtins: [HOST_MODULE], conditions: Array.intersection(defaultServerConditions, defaultClientConditions) } } },
        plugins: [
            checks(),
            withFilter(Macros(), {
                transform: {
                    id: { include: [/\.[cm]?[jt]sx?$/u], exclude: [/node_modules/u, /\.d\.[cm]?ts$/u] },
                    code: MACRO_IMPORT,
                },
            }),
            {
                name: 'uxp',
                sharedDuringBuild: true,
                buildStart() {
                    this.addWatchFile(join(this.environment.config.root, UxpManifest.file));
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
                        const tools = yield* Effect.all(
                            {
                                frame: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/frame'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/frame') }),
                                master: Effect.tryPromise({ try: () => import('@rasm/iconography/source/master'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/source/master') }),
                                renderer: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/renderer'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/renderer') }),
                                theme: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/theme'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/theme') }),
                                jsonc: Effect.tryPromise({ try: () => import('jsonc-parser'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load jsonc-parser') }),
                                node: Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @effect/platform-node/NodeServices') }),
                            },
                            { concurrency: 'unbounded' },
                        );
                        const services = Layer.provideMerge(tools.renderer.Renderer.layer, Layer.merge(tools.node.layer, Digest.layerWebCrypto));
                        yield* Effect.gen({ self: this }, function* () {
                            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                            const { root } = this.environment.config;
                            const source = yield* fs.readFileString(path.join(root, UxpManifest.file));
                            const { host, entrypoints } = yield* Schema.decodeEffect(UxpManifest.Json)(source);
                            const entry = yield* Effect.fromOption(
                                Array.findFirst(Record.values(bundle), (chunk) => chunk.type === 'chunk' && chunk.isEntry),
                                () => new Cause.NoSuchElementError('UXP bundle emits no entry chunk'),
                            );
                            const icons: readonly { readonly at: JSONPath; readonly species: keyof typeof UxpManifest.iconSizes; readonly stem: string; readonly drawing: string }[] = [
                                { at: ['icons'], species: 'pluginList', stem: 'plugin', drawing: path.resolve(root, mark) },
                                ...Array.filterMap(entrypoints, (entrypoint, index) => {
                                    if (!UxpManifest.fields.entrypoints.value.guards.panel(entrypoint)) {
                                        return Result.failVoid;
                                    }
                                    return Result.succeed({ at: ['entrypoints', index, 'icons'], species: 'toolbar' as const, stem: entrypoint.id, drawing: path.join(root, 'icons', `${entrypoint.id}.svg`) });
                                }),
                            ];
                            icons.forEach(({ drawing }) => {
                                this.addWatchFile(drawing);
                            });
                            const [renderer, themes] = yield* Effect.all([
                                tools.renderer.Renderer,
                                Effect.forEach(Record.toEntries(TONES), ([tone, theme]) => Effect.map(Schema.decodeEffect(tools.theme.Theme)({ color: UxpManifest.fill(host.app, Array.headNonEmpty(theme)) }), (resolved) => ({ tone, theme: resolved }))),
                            ]);
                            const files = yield* Effect.forEach(
                                icons,
                                Effect.fnUntraced(function* ({ species, stem, drawing }) {
                                    const master = yield* tools.master.Master.fromFile(drawing);
                                    const variants = themes.flatMap(({ tone, theme }) => SCALES.map((factor) => ({ fileName: `icons/${stem}-${tone}@${factor}x.png`, theme, width: UxpManifest.iconSizes[species] * factor })));
                                    return yield* Effect.forEach(variants, ({ fileName, theme, width }) => Effect.map(renderer.png(master, { theme, frame: tools.frame.Frame.cases.PixelGrid.make({ width }) }), (png) => ({ fileName, source: png })), { concurrency: 'unbounded' });
                                }),
                                { concurrency: 'unbounded' },
                            );
                            const edits: readonly (readonly [JSONPath, unknown])[] = [
                                [['main'], entry.fileName],
                                ...Array.map(icons, ({ at, species, stem }): readonly [JSONPath, unknown] => [at, Record.collect(TONES, (tone, theme) => ({ ...Struct.Record(['width', 'height'], UxpManifest.iconSizes[species]), path: `icons/${stem}-${tone}.png`, scale: SCALES, theme, species: [species] }))]),
                                [['featureFlags', 'unhandledRejection'], true],
                                ...linkEdits,
                            ];
                            [{ fileName: UxpManifest.file, source: edits.reduce((text, [jsonPath, value]) => tools.jsonc.applyEdits(text, tools.jsonc.modify(text, jsonPath, value, { formattingOptions: { insertSpaces: true, tabSize: 4 } })), source) }, ...Array.flatten(files)].forEach((file) => {
                                this.emitFile({ type: 'asset', ...file });
                            });
                        }).pipe(Effect.provide(services));
                    }).pipe(Effect.runPromise);
                },
            } satisfies Plugin,
        ],
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { uxpConfig };
