import { join, resolve } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { IconFamily } from '@rasm/iconography/family';
import { Frame } from '@rasm/iconography/rendering/frame';
import { IconGrid } from '@rasm/iconography/rendering/grid';
import { Renderer } from '@rasm/iconography/rendering/renderer';
import { Resvg } from '@rasm/iconography/rendering/resvg.node';
import { IconTheme } from '@rasm/iconography/rendering/theme';
import { Array, Cause, Effect, FileSystem, Formatter, Layer, Option, type Path, Record, Result, Schema, Struct } from 'effect';
import { Url } from 'effect/http';
import { applyEdits, type JSONPath, modify } from 'jsonc-parser';
import type { Rolldown } from 'vite';
import { UxpManifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const SCALES = [1, 2];
const SCHEMES = Array.groupBy(Struct.keys(UxpManifest.themes), (theme): string => UxpManifest.themes[theme]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.decodeEffect(UxpManifest.Json);
const decodeGrid = Schema.decodeEffect(IconGrid);
const decodeTheme = Schema.decodeEffect(IconTheme);

const emitManifest = Effect.fnUntraced(
    function* (context: Pick<Rolldown.PluginContext, 'addWatchFile' | 'emitFile'>, { root, main, mark, link }: { readonly root: string; readonly main: string; readonly mark: string; readonly link: Effect.Effect<URL, Error, FileSystem.FileSystem | Path.Path> | undefined }) {
        const source = yield* FileSystem.FileSystem.use((fs) => fs.readFileString(join(root, UxpManifest.file)));
        const { host, icons: declaredIcons, entrypoints } = yield* decodeManifest(source);
        const icons: readonly { readonly jsonPath: JSONPath; readonly species: keyof typeof UxpManifest.iconSizes; readonly stem: string; readonly drawing: string }[] = [
            ...(declaredIcons === undefined ? [{ jsonPath: ['icons'], species: 'pluginList' as const, stem: 'plugin', drawing: resolve(root, mark) }] : []),
            ...Array.filterMap(entrypoints, (entrypoint, index) => (entrypoint.type === 'panel' && entrypoint.icons === undefined ? Result.succeed({ jsonPath: ['entrypoints', index, 'icons'], species: 'toolbar' as const, stem: entrypoint.id, drawing: join(root, 'icons', `${entrypoint.id}.svg`) }) : Result.failVoid)),
        ];
        icons.forEach(({ drawing }) => {
            context.addWatchFile(drawing);
        });
        const [renderer, themes, grids, loadedIcons, endpoint] = yield* Effect.all([
            Renderer,
            Effect.forEach(Record.toEntries(SCHEMES), ([scheme, themesOfScheme]) => Effect.map(decodeTheme({ color: UxpManifest.foregroundColor(host.app, Array.headNonEmpty(themesOfScheme), 1) }), (theme) => ({ scheme, theme }))),
            Effect.orDie(Effect.all(Record.map(UxpManifest.iconGrids, (grid) => decodeGrid(grid)))),
            Effect.forEach(icons, (row) => Effect.map(IconFamily.fromFiles(row.drawing), (icon) => ({ ...row, icon })), { concurrency: 'unbounded' }),
            Effect.transposeOption(Option.fromUndefinedOr(link)),
        ]);
        const gridFailures = yield* Effect.filterMapEffect(
            loadedIcons,
            ({ species, drawing, icon }) => Effect.map(renderer.ink(icon), (ink) => Array.match(grids[species].verify(ink), { onEmpty: () => Result.failVoid, onNonEmpty: (findings) => Result.succeed(`${drawing} breaks the ${species} grid: ${Formatter.format(findings)}`) })),
            { concurrency: 'unbounded' },
        );
        yield* Array.isArrayNonEmpty(gridFailures) ? new Cause.IllegalArgumentError(gridFailures.join('\n')) : Effect.void;
        const files = yield* Effect.forEach(
            loadedIcons.flatMap(({ species, stem, icon }) => themes.flatMap(({ scheme, theme }) => SCALES.map((scale) => ({ fileName: `icons/${stem}-${scheme}@${scale}x.png`, icon, theme, width: UxpManifest.iconSizes[species] * scale })))),
            ({ fileName, icon, theme, width }) => Effect.map(renderer.png(icon, { theme, frame: Frame.cases.PixelGrid.make({ width, snap: {} }), opacity: UxpManifest.hosts[host.app].opacity }), (png) => ({ fileName, source: png })),
            { concurrency: 'unbounded' },
        );
        const edits: readonly (readonly [JSONPath, unknown])[] = [
            [['main'], main],
            [['featureFlags', 'unhandledRejection'], true],
            [['featureFlags', 'uncaughtException'], true],
            ...Array.map(icons, ({ jsonPath, species, stem }): readonly [JSONPath, unknown] => [jsonPath, Record.collect(SCHEMES, (scheme, theme) => ({ ...Struct.Record(['width', 'height'], UxpManifest.iconSizes[species]), path: `icons/${stem}-${scheme}.png`, scale: SCALES, theme, species: [species] }))]),
            ...Option.match(endpoint, {
                onNone: () => [],
                onSome: (url): readonly (readonly [JSONPath, unknown])[] => [
                    [['host', 'data', 'loadEvent'], 'startup'],
                    [['requiredPermissions', 'network', 'domains'], [Url.setProtocol(url, url.protocol.replace('http', 'ws')).origin]],
                ],
            }),
        ];
        [{ fileName: UxpManifest.file, source: edits.reduce((text, [path, value]) => applyEdits(text, modify(text, path, value, {})), source) }, ...files].forEach((file) => {
            context.emitFile({ type: 'asset', ...file });
        });
    },
    Effect.provide(Layer.provideMerge(Resvg.layer(), layer)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { emitManifest };
