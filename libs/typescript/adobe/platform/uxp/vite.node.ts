import { isBuiltin } from 'node:module';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream } from '@exodus/bytes/encoding-lite.js';
import { paint } from '@rasm/icons';
import { checks } from '@rasm/vite/checks';
import { Array, Cause, Effect, FileSystem, Path, Record, Result, Schema, String, Struct } from 'effect';
import { Url } from 'effect/http';
import { applyEdits, type JSONPath, modify } from 'jsonc-parser';
import Macros from 'unplugin-macros/vite';
import { defaultClientConditions, defaultServerConditions, type Plugin, type UserConfig } from 'vite';
import { UxpManifest } from '#/manifest.shared';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOST_MODULE = /^adobe:/u;
const SCALES = [1, 2];
const DEFAULT_MARK = fileURLToPath(import.meta.resolve('#/icons/mark.svg'));
const ENCODING_MODULE = fileURLToPath(import.meta.resolve('@exodus/bytes/encoding-lite.js'));
const ENCODING_INJECT = Record.map({ TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream }, (_, name): [string, string] => [ENCODING_MODULE, name]);
const TONES = Array.groupBy(Struct.keys(UxpManifest.themes), (theme): string => UxpManifest.themes[theme]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderIcons = (app: UxpManifest['host']['app'], species: keyof typeof UxpManifest.iconSizes, stem: string, drawing: string) =>
    Record.collect(TONES, (tone, theme) => {
        const side = UxpManifest.iconSizes[species];
        const color = UxpManifest.fill(app, Array.headNonEmpty(theme));
        return {
            row: { width: side, height: side, path: `icons/${stem}-${tone}.png`, scale: SCALES, theme, species: [species] },
            files: Effect.forEach(SCALES, (factor) => Effect.map(paint([drawing], { color }, { width: side * factor }), (source) => ({ fileName: `icons/${stem}-${tone}@${factor}x.png`, source })), {
                concurrency: 'unbounded',
            }),
        };
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const uxpConfig = ({ link, mark = DEFAULT_MARK }: { readonly link?: URL | undefined; readonly mark?: string | undefined } = {}): UserConfig => {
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
            minify: true,
            target: Record.collect(UxpManifest.engine, (browser, version) => `${browser}${version}`),
            rolldownOptions: {
                platform: 'neutral',
                transform: { inject: ENCODING_INJECT },
                output: { format: 'cjs', entryFileNames: '[name].js', paths: String.replace(HOST_MODULE, ''), codeSplitting: false, sourcemapExcludeSources: true, minify: { mangle: false } },
            },
        },
        environments: { ssr: { resolve: { noExternal: true, builtins: [HOST_MODULE], conditions: Array.intersection(defaultServerConditions, defaultClientConditions) } } },
        plugins: [
            checks(),
            Macros(),
            {
                name: 'uxp',
                resolveId: {
                    order: 'pre',
                    handler(id, importer) {
                        return isBuiltin(id) ? this.error(`${importer ?? id} imports ${id}, a Node builtin the UXP host lacks`) : undefined;
                    },
                },
                generateBundle(_, bundle) {
                    return Effect.gen({ self: this }, function* () {
                        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
                        const { root } = this.environment.config;
                        const source = yield* fs.readFileString(path.join(root, UxpManifest.file));
                        const { host, entrypoints } = yield* Schema.decodeEffect(UxpManifest.Json)(source);
                        const entry = yield* Effect.fromOption(
                            Array.findFirst(Record.values(bundle), (chunk) => chunk.type === 'chunk' && chunk.isEntry),
                            () => new Cause.NoSuchElementError('UXP bundle emits no entry chunk'),
                        );
                        const isPanel = UxpManifest.fields.entrypoints.value.guards.panel;
                        const plugin = renderIcons(host.app, 'pluginList', 'plugin', path.resolve(root, mark));
                        const panels = Array.filterMap(entrypoints, (entrypoint, index) => (isPanel(entrypoint) ? Result.succeed({ index, icons: renderIcons(host.app, 'toolbar', entrypoint.id, path.join(root, 'icons', `${entrypoint.id}.svg`)) }) : Result.failVoid));
                        const edits: readonly (readonly [JSONPath, unknown])[] = [
                            [['main'], entry.fileName],
                            [['icons'], Array.map(plugin, Struct.get('row'))],
                            ...Array.map(panels, ({ index, icons }): readonly [JSONPath, unknown] => [['entrypoints', index, 'icons'], Array.map(icons, Struct.get('row'))]),
                            [['featureFlags', 'unhandledRejection'], true],
                            ...linkEdits,
                        ];
                        const icons = yield* Effect.forEach([...plugin, ...Array.flatMap(panels, Struct.get('icons'))], Struct.get('files'), { concurrency: 'unbounded' });
                        this.emitFile({ type: 'asset', fileName: UxpManifest.file, source: Array.reduce(edits, source, (text, [jsonPath, value]) => applyEdits(text, modify(text, jsonPath, value, { formattingOptions: { insertSpaces: true, tabSize: 4 } }))) });
                        Array.flatten(icons).forEach((file) => {
                            this.emitFile({ type: 'asset', ...file });
                        });
                    }).pipe(Effect.provide(layer), Effect.runPromise);
                },
            } satisfies Plugin,
        ],
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { uxpConfig };
