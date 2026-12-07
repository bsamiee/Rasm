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

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadBundleTools = () =>
    Effect.all(
        {
            frame: Effect.tryPromise({ try: () => import('@rasm/iconography/frame'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/frame') }),
            master: Effect.tryPromise({ try: () => import('@rasm/iconography/master'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/master') }),
            renderer: Effect.tryPromise({ try: () => import('@rasm/iconography/node/renderer'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/node/renderer') }),
            theme: Effect.tryPromise({ try: () => import('@rasm/iconography/theme'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/theme') }),
            jsonc: Effect.tryPromise({ try: () => import('jsonc-parser'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load jsonc-parser') }),
            node: Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @effect/platform-node/NodeServices') }),
        },
        { concurrency: 'unbounded' },
    );

const renderIcons = (tools: Effect.Success<ReturnType<typeof loadBundleTools>>, app: UxpManifest['host']['app'], species: keyof typeof UxpManifest.iconSizes, stem: string, drawing: string) => {
    const side = UxpManifest.iconSizes[species];
    return {
        rows: Record.collect(TONES, (tone, theme) => ({ width: side, height: side, path: `icons/${stem}-${tone}.png`, scale: SCALES, theme, species: [species] })),
        files: Effect.gen(function* () {
            const [renderer, master] = yield* Effect.all([tools.renderer.Renderer, tools.master.Master.fromFile(drawing)]);
            const themes = yield* Effect.forEach(Record.toEntries(TONES), ([tone, theme]) => Effect.map(Schema.decodeEffect(tools.theme.Theme)({ color: UxpManifest.fill(app, Array.headNonEmpty(theme)) }), (resolved) => ({ tone, theme: resolved })));
            const variants = themes.flatMap(({ tone, theme }) => SCALES.map((factor) => ({ fileName: `icons/${stem}-${tone}@${factor}x.png`, theme, width: side * factor })));
            return yield* Effect.forEach(variants, ({ fileName, theme, width }) => Effect.map(renderer.png(master, { theme, frame: tools.frame.Frame.cases.PixelGrid.make({ width }) }), (source) => ({ fileName, source })), { concurrency: 'unbounded' });
        }),
    };
};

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
                        const tools = yield* loadBundleTools();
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
                            const markPath = path.resolve(root, mark);
                            this.addWatchFile(markPath);
                            const plugin = renderIcons(tools, host.app, 'pluginList', 'plugin', markPath);
                            const panels = Array.filterMap(entrypoints, (entrypoint, index) => {
                                if (!UxpManifest.fields.entrypoints.value.guards.panel(entrypoint)) {
                                    return Result.failVoid;
                                }
                                const drawing = path.join(root, 'icons', `${entrypoint.id}.svg`);
                                this.addWatchFile(drawing);
                                return Result.succeed({ index, icons: renderIcons(tools, host.app, 'toolbar', entrypoint.id, drawing) });
                            });
                            const edits: readonly (readonly [JSONPath, unknown])[] = [
                                [['main'], entry.fileName],
                                [['icons'], plugin.rows],
                                ...Array.map(panels, ({ index, icons }): readonly [JSONPath, unknown] => [['entrypoints', index, 'icons'], icons.rows]),
                                [['featureFlags', 'unhandledRejection'], true],
                                ...linkEdits,
                            ];
                            const icons = yield* Effect.forEach([plugin, ...Array.map(panels, Struct.get('icons'))], Struct.get('files'), { concurrency: 'unbounded' });
                            this.emitFile({ type: 'asset', fileName: UxpManifest.file, source: edits.reduce((text, [jsonPath, value]) => tools.jsonc.applyEdits(text, tools.jsonc.modify(text, jsonPath, value, { formattingOptions: { insertSpaces: true, tabSize: 4 } })), source) });
                            Array.flatten(icons).forEach((file) => {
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
