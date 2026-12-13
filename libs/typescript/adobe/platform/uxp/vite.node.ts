import { builtinModules, isBuiltin } from 'node:module';
import { dirname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream } from '@exodus/bytes/encoding-lite.js';
import { checks } from '@rasm/vite/checks';
import { macros } from '@rasm/vite/macros';
import { Array, Cause, Effect, FileSystem, Formatter, Layer, Path, Record, Result, Schema, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Url } from 'effect/http';
import type { JSONPath } from 'jsonc-parser';
import { defaultClientConditions, defaultServerConditions, normalizePath, type Plugin, searchForWorkspaceRoot, type UserConfig } from 'vite';
import { UxpManifest } from '#/manifest';
import { fill } from '#/manifest-theme';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOST_MODULE = /^adobe:/u;
const NODE_BUILTIN = new RegExp(
    `^(?:node:|(?:${builtinModules
        .filter((name) => !name.startsWith('node:'))
        .map(RegExp.escape)
        .join('|')})(?:/|$))`,
    'u',
);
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

const decodeManifest = Schema.decodeEffect(UxpManifest.Json);
const uxpConfig = ({ link, mark = fileURLToPath(import.meta.resolve('#/mark.svg')) }: { readonly link?: { readonly config: URL; readonly server: string } | undefined; readonly mark?: string | undefined } = {}): UserConfig => {
    const linked = Array.fromNullishOr(link).map(({ config, server }) => ({ config, server, file: fileURLToPath(config) }));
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
            macros(),
            {
                name: 'uxp',
                sharedDuringBuild: true,
                api: { nx: { inputs: linked.map(({ file }) => ({ fileset: `{workspaceRoot}/${normalizePath(relative(searchForWorkspaceRoot(dirname(file)), file))}` })) } },
                buildStart() {
                    [join(this.environment.config.root, UxpManifest.file), ...linked.map(Struct.get('file'))].forEach((file) => {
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
                        const tools = yield* Effect.all(
                            {
                                frame: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/frame'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/frame') }),
                                grid: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/grid'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/grid') }),
                                icon: Effect.tryPromise({ try: () => import('@rasm/iconography/icon'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/icon') }),
                                renderer: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/renderer'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/renderer') }),
                                resvg: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/renderer.node'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/renderer.node') }),
                                theme: Effect.tryPromise({ try: () => import('@rasm/iconography/rendition/theme'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/iconography/rendition/theme') }),
                                jsonc: Effect.tryPromise({ try: () => import('jsonc-parser'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load jsonc-parser') }),
                                node: Effect.tryPromise({ try: () => import('@effect/platform-node/NodeServices'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @effect/platform-node/NodeServices') }),
                            },
                            { concurrency: 'unbounded' },
                        );
                        const services = Layer.provideMerge(tools.resvg.ResvgRenderer.layer, Layer.merge(tools.node.layer, Digest.layerWebCrypto));
                        yield* Effect.gen({ self: this }, function* () {
                            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                            const { root } = this.environment.config;
                            const linkEdits = yield* Effect.forEach(linked, ({ config, server }) =>
                                Effect.tryPromise({ try: () => import('@rasm/mcp/client/server-config.node'), catch: (cause) => new Cause.UnknownError(cause, 'failed to load @rasm/mcp/client/server-config.node') }).pipe(
                                    Effect.flatMap(({ ServerConfig }) => ServerConfig.serverUrl(config, server)),
                                    Effect.map((url): readonly (readonly [JSONPath, unknown])[] => [
                                        [['host', 'data', 'loadEvent'], 'startup'],
                                        [['requiredPermissions', 'network', 'domains'], [Url.setProtocol(url, url.protocol === 'https:' || url.protocol === 'wss:' ? 'wss:' : 'ws:').origin]],
                                    ]),
                                ),
                            );
                            const source = yield* fs.readFileString(path.join(root, UxpManifest.file));
                            const { host, entrypoints } = yield* decodeManifest(source);
                            const entry = yield* Effect.fromOption(
                                Array.findFirst(Record.values(bundle), (chunk) => chunk.type === 'chunk' && chunk.isEntry),
                                () => new Cause.NoSuchElementError('UXP bundle emits no entry chunk'),
                            );
                            const icons: readonly { readonly at: JSONPath; readonly species: keyof typeof UxpManifest.iconSizes; readonly stem: string; readonly drawing: string }[] = [
                                { at: ['icons'], species: 'pluginList', stem: 'plugin', drawing: path.resolve(root, mark) },
                                ...Array.filterMap(entrypoints, (entrypoint, index) =>
                                    UxpManifest.fields.entrypoints.value.guards.panel(entrypoint) ? Result.succeed({ at: ['entrypoints', index, 'icons'], species: 'toolbar' as const, stem: entrypoint.id, drawing: path.join(root, 'icons', `${entrypoint.id}.svg`) }) : Result.failVoid,
                                ),
                            ];
                            icons.forEach(({ drawing }) => {
                                this.addWatchFile(drawing);
                            });
                            const [renderer, themes, grids, drawn] = yield* Effect.all([
                                tools.renderer.Renderer,
                                Effect.forEach(Record.toEntries(TONES), ([tone, theme]) => Effect.map(Schema.decodeEffect(tools.theme.Theme)({ color: fill(host.app, Array.headNonEmpty(theme)) }), (resolved) => ({ tone, theme: resolved }))),
                                Effect.orDie(Effect.all(Record.map(UxpManifest.grid, (stated) => Schema.decodeEffect(tools.grid.Grid)(stated)))),
                                Effect.forEach(icons, (stated) => Effect.map(tools.icon.Icon.fromFiles(stated.drawing), (icon) => ({ ...stated, icon })), { concurrency: 'unbounded' }),
                            ]);
                            const flagged = yield* Effect.filterMapEffect(
                                drawn,
                                ({ species, drawing, icon }) =>
                                    Effect.map(renderer.ink(icon), (ink) =>
                                        Array.match(grids[species].audit(ink), {
                                            onEmpty: () => Result.failVoid,
                                            onNonEmpty: (findings) => Result.succeed({ drawing, species, findings }),
                                        }),
                                    ),
                                { concurrency: 'unbounded' },
                            );
                            yield* Array.isArrayNonEmpty(flagged) ? new Cause.UnknownError(flagged, flagged.map(({ drawing, species, findings }) => `${drawing} breaks the ${species} grid: ${Formatter.format(findings)}`).join('\n')) : Effect.void;
                            const files = yield* Effect.forEach(
                                drawn,
                                ({ species, stem, icon }) =>
                                    Effect.forEach(
                                        themes.flatMap(({ tone, theme }) => SCALES.map((factor) => ({ fileName: `icons/${stem}-${tone}@${factor}x.png`, theme, width: UxpManifest.iconSizes[species] * factor }))),
                                        ({ fileName, theme, width }) => Effect.map(renderer.png(icon, { theme, frame: tools.frame.Frame.cases.PixelGrid.make({ width, fit: tools.frame.Frame.Fit.cases.Snapped.make({}) }) }), (png) => ({ fileName, source: png })),
                                        { concurrency: 'unbounded' },
                                    ),
                                { concurrency: 'unbounded' },
                            );
                            const edits: readonly (readonly [JSONPath, unknown])[] = [
                                [['main'], entry.fileName],
                                ...Array.map(icons, ({ at, species, stem }): readonly [JSONPath, unknown] => [at, Record.collect(TONES, (tone, theme) => ({ ...Struct.Record(['width', 'height'], UxpManifest.iconSizes[species]), path: `icons/${stem}-${tone}.png`, scale: SCALES, theme, species: [species] }))]),
                                [['featureFlags', 'unhandledRejection'], true],
                                ...linkEdits.flat(),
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
