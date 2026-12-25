import type { ChartFocusState, ChartScene } from '@tanstack/charts/types';
import { Effect, Schema, Stream } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { SceneSeries } from '#/scene/series';

// --- [TYPES] ---------------------------------------------------------------------------

const Scene = Schema.declare((value): value is ChartScene => typeof value === 'object' && value !== null && 'nodes' in value);

const Focus = Schema.declare((value): value is ChartFocusState => typeof value === 'object' && value !== null && 'primary' in value);

// --- [COMPOSITION] ---------------------------------------------------------------------

const messages = { Unavailable: {} } as const;

const Message = UiSchema.TaggedEnum(messages);

const Raster = Object.assign(
    Mount.make('ChartRaster', { args: { scene: Scene, focus: Schema.NullOr(Focus), emphasis: Schema.NullOr(Schema.String), dimmed: Schema.Finite } }, (node: HTMLElement, _initial, changes) =>
        Effect.gen(function* () {
            const { createCanvasChartRenderer } = yield* Effect.promise(() => import('@tanstack/charts/canvas'));
            const surface = yield* Effect.acquireRelease(
                Effect.sync(() => createCanvasChartRenderer().mount(node, () => undefined)),
                (mounted) =>
                    Effect.sync(() => {
                        mounted.destroy();
                    }),
            );
            const scenes = changes.pipe(
                Stream.changesWith((one, other) => one.scene === other.scene && one.emphasis === other.emphasis),
                Stream.tap(({ scene, emphasis, dimmed }) =>
                    Effect.sync(() => {
                        surface.render({ ...scene, nodes: new SceneSeries(scene.colors).dim(scene.nodes, emphasis, dimmed) }, { ariaLabel: '', tabIndex: -1 });
                    }),
                ),
            );
            yield* scenes.pipe(
                Stream.merge(changes),
                Stream.runForEach(({ focus }) =>
                    Effect.sync(() => {
                        surface.paintFocus(focus);
                    }),
                ),
            );
        }).pipe(
            Effect.scoped,
            Effect.as(Component.noop),
            Effect.catchDefect((defect) => Effect.as(Effect.logDebug(defect), Message.Unavailable())),
        ),
    ),
    { messages },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Raster };
