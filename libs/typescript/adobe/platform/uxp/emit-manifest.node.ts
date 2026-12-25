import { join, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { Icon } from '@rasm/iconography/icon';
import { Frame } from '@rasm/iconography/rendition/frame';
import { Grid } from '@rasm/iconography/rendition/grid';
import { Renderer } from '@rasm/iconography/rendition/renderer';
import { ResvgRenderer } from '@rasm/iconography/rendition/renderer.node';
import { Theme } from '@rasm/iconography/rendition/theme';
import { ServerConfig } from '@rasm/mcp/client/server-config.node';
import { Array, Cause, Effect, FileSystem, Formatter, Layer, Option, Record, Result, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Url } from 'effect/http';
import { applyEdits, type JSONPath, modify } from 'jsonc-parser';
import type { Rolldown } from 'vite';
import { glyphColor } from '#/glyph-color';
import { UxpManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const FORMAT = { formattingOptions: { insertSpaces: true, tabSize: 4 } };
const SCALES = [1, 2];
const TONES = Array.groupBy(Struct.keys(UxpManifest.themes), (theme): string => UxpManifest.themes[theme]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.decodeEffect(UxpManifest.Json);
const decodeGrid = Schema.decodeEffect(Grid);
const decodeTheme = Schema.decodeEffect(Theme);

const emitManifest = Effect.fnUntraced(
    function* (context: Pick<Rolldown.PluginContext, 'addWatchFile' | 'emitFile'>, { root, main, mark, link }: { readonly root: string; readonly main: string; readonly mark: string; readonly link: { readonly config: URL; readonly server: string } | undefined }) {
        const source = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, UxpManifest.file)));
        const { host, entrypoints } = yield* decodeManifest(source);
        const icons: readonly { readonly at: JSONPath; readonly species: keyof typeof UxpManifest.iconSizes; readonly stem: string; readonly drawing: string }[] = [
            { at: ['icons'], species: 'pluginList', stem: 'plugin', drawing: resolve(root, mark) },
            ...Array.filterMap(entrypoints, (entrypoint, index) => (UxpManifest.fields.entrypoints.value.guards.panel(entrypoint) ? Result.succeed({ at: ['entrypoints', index, 'icons'], species: 'toolbar' as const, stem: entrypoint.id, drawing: join(root, 'icons', `${entrypoint.id}.svg`) }) : Result.failVoid)),
        ];
        icons.forEach(({ drawing }) => {
            context.addWatchFile(drawing);
        });
        const [renderer, themes, grids, drawn, endpoint] = yield* Effect.all([
            Renderer,
            Effect.forEach(Record.toEntries(TONES), ([tone, held]) => Effect.map(decodeTheme({ color: glyphColor(host.app, Array.headNonEmpty(held)) }), (theme) => ({ tone, theme }))),
            Effect.orDie(Effect.all(Record.map(UxpManifest.grid, (stated) => decodeGrid(stated)))),
            Effect.forEach(icons, (stated) => Effect.map(Icon.fromFiles(stated.drawing), (icon) => ({ ...stated, icon })), { concurrency: 'unbounded' }),
            Option.fromUndefinedOr(link).pipe(
                Option.map(({ config, server }) => ServerConfig.serverUrl(config, server)),
                Effect.transposeOption,
            ),
        ]);
        const flagged = yield* Effect.filterMapEffect(
            drawn,
            ({ species, drawing, icon }) => Effect.map(renderer.ink(icon), (ink) => Array.match(grids[species].audit(ink), { onEmpty: () => Result.failVoid, onNonEmpty: (findings) => Result.succeed(`${drawing} breaks the ${species} grid: ${Formatter.format(findings)}`) })),
            { concurrency: 'unbounded' },
        );
        yield* Array.isArrayNonEmpty(flagged) ? new Cause.IllegalArgumentError(flagged.join('\n')) : Effect.void;
        const files = yield* Effect.forEach(
            drawn.flatMap(({ species, stem, icon }) => themes.flatMap(({ tone, theme }) => SCALES.map((scale) => ({ fileName: `icons/${stem}-${tone}@${scale}x.png`, icon, theme, width: UxpManifest.iconSizes[species] * scale })))),
            ({ fileName, icon, theme, width }) => Effect.map(renderer.png(icon, { theme, frame: Frame.cases.PixelGrid.make({ width, fit: Frame.Fit.cases.Snapped.make({}) }) }), (png) => ({ fileName, source: png })),
            { concurrency: 'unbounded' },
        );
        const edits: readonly (readonly [JSONPath, unknown])[] = [
            [['main'], main],
            [['featureFlags', 'unhandledRejection'], true],
            ...Array.map(icons, ({ at, species, stem }): readonly [JSONPath, unknown] => [at, Record.collect(TONES, (tone, theme) => ({ ...Struct.Record(['width', 'height'], UxpManifest.iconSizes[species]), path: `icons/${stem}-${tone}.png`, scale: SCALES, theme, species: [species] }))]),
            ...Option.match(endpoint, {
                onNone: () => [],
                onSome: (url): readonly (readonly [JSONPath, unknown])[] => [
                    [['host', 'data', 'loadEvent'], 'startup'],
                    [['requiredPermissions', 'network', 'domains'], [Url.setProtocol(url, url.protocol === 'https:' ? 'wss:' : 'ws:').origin]],
                ],
            }),
        ];
        [{ fileName: UxpManifest.file, source: edits.reduce((text, [path, value]) => applyEdits(text, modify(text, path, value, FORMAT)), source) }, ...files].forEach((file) => {
            context.emitFile({ type: 'asset', ...file });
        });
    },
    Effect.provide(Layer.provideMerge(ResvgRenderer.layer, Layer.merge(layer, Digest.layerWebCrypto))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitManifest };
