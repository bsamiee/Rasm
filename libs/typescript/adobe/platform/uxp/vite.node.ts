import { isBuiltin } from 'node:module';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream } from '@exodus/bytes/encoding-lite.js';
import { paint } from '@rasm/icons';
import { checks } from '@rasm/vite/checks';
import { Array, Effect, FileSystem, Record, Result, Schema, String, Struct } from 'effect';
import { applyEdits, type JSONPath, modify } from 'jsonc-parser';
import Macros from 'unplugin-macros/vite';
import { defaultClientConditions, defaultServerConditions, type Plugin, type UserConfig } from 'vite';
import { UxpManifest } from '#/manifest.shared';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOST_MODULE = /^adobe:/u;
const SCALES = [1, 2];
const TONES = Array.groupBy(Struct.keys(UxpManifest.themes), (theme): string => UxpManifest.themes[theme]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const renderIcons = (app: UxpManifest['host']['app'], species: keyof typeof UxpManifest.iconSizes, stem: string, drawing: string) =>
    Record.collect(TONES, (tone, theme) => ({
        row: { width: UxpManifest.iconSizes[species], height: UxpManifest.iconSizes[species], path: `icons/${stem}-${tone}.png`, scale: SCALES, theme, species: [species] },
        files: Effect.forEach(SCALES, (factor) => paint([drawing], { color: UxpManifest.fill(app, Array.headNonEmpty(theme)) }, { width: UxpManifest.iconSizes[species] * factor }).pipe(Effect.bindTo('source'), Effect.map(Struct.assign({ fileName: `icons/${stem}-${tone}@${factor}x.png` }))), {
            concurrency: 'unbounded',
        }),
    }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const uxpConfig = ({ link, mark = fileURLToPath(import.meta.resolve('#/icons/mark.svg')) }: { readonly link?: URL | undefined; readonly mark?: string | undefined } = {}): UserConfig => {
    const linkEdits: readonly (readonly [JSONPath, unknown])[] =
        link === undefined
            ? []
            : [
                  [['host', 'data', 'loadEvent'], 'startup'],
                  [['requiredPermissions', 'network', 'domains'], [link.origin.replace(/^http/u, 'ws')]],
              ];
    return {
        build: {
            ssr: 'main.ts',
            sourcemap: true,
            minify: true,
            target: Record.collect(UxpManifest.engine, (browser, version) => `${browser}${version}`),
            rolldownOptions: {
                platform: 'neutral',
                transform: { inject: Record.map({ TextDecoder, TextDecoderStream, TextEncoder, TextEncoderStream }, (_, name): [string, string] => [fileURLToPath(import.meta.resolve('@exodus/bytes/encoding-lite.js')), name]) },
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
                        const fs = yield* FileSystem.FileSystem;
                        const { root } = this.environment.config;
                        const source = yield* fs.readFileString(join(root, UxpManifest.file));
                        const { host, entrypoints } = yield* Schema.decodeEffect(UxpManifest.Json)(source);
                        const entry = yield* Effect.fromNullishOr(Object.values(bundle).find((chunk) => chunk.type === 'chunk' && chunk.isEntry));
                        const plugin = renderIcons(host.app, 'pluginList', 'plugin', resolve(root, mark));
                        const panels = Array.filterMap(entrypoints, ({ type, id }, index) => (type === 'panel' ? Result.succeed({ index, icons: renderIcons(host.app, 'toolbar', id, join(root, 'icons', `${id}.svg`)) }) : Result.failVoid));
                        const edits: readonly (readonly [JSONPath, unknown])[] = [
                            [['main'], entry.fileName],
                            [['icons'], Array.map(plugin, Struct.get('row'))],
                            ...Array.map(panels, ({ index, icons }): readonly [JSONPath, unknown] => [['entrypoints', index, 'icons'], Array.map(icons, Struct.get('row'))]),
                            [['featureFlags', 'unhandledRejection'], true],
                            ...linkEdits,
                        ];
                        const icons = yield* Effect.forEach([...plugin, ...Array.flatMap(panels, Struct.get('icons'))], Struct.get('files'), { concurrency: 'unbounded' });
                        this.emitFile({ type: 'asset', fileName: UxpManifest.file, source: edits.reduce((text, [path, value]) => applyEdits(text, modify(text, path, value, { formattingOptions: { insertSpaces: true, tabSize: 4 } })), source) });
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
