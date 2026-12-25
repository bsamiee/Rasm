import type { ChartFocusState, ChartScene } from '@tanstack/charts/types';
import { Effect, Function, Number, Predicate, Queue, Schema, Stream, UndefinedOr } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { SceneSeries } from '#/scene/series';

// --- [TYPES] ---------------------------------------------------------------------------

const Scene = Schema.declare((value): value is ChartScene => Predicate.hasProperty(value, 'nodes'));

const Focus = Schema.declare((value): value is ChartFocusState => Predicate.hasProperty(value, 'primary'));

const messages = { Unavailable: {} } as const;

const Message = UiSchema.TaggedEnum(messages);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Raster = Object.assign(
    Mount.make('ChartRaster', { args: { scene: Scene, focus: Schema.NullOr(Focus), emphasis: Schema.NullOr(Schema.String), dimmed: Schema.Finite } }, (node: HTMLElement, _initial, changes) =>
        Effect.gen(function* () {
            const { createCanvasChartRenderer } = yield* Effect.promise(() => import('@tanstack/charts/canvas'));
            const stale = yield* Queue.sliding<void>(1);
            const surface = yield* Effect.acquireRelease(
                Effect.sync(() =>
                    createCanvasChartRenderer().mount(node, () => {
                        Queue.offerUnsafe(stale, undefined);
                    }),
                ),
                (mounted) =>
                    Effect.sync(() => {
                        mounted.destroy();
                    }),
            );
            const repaints = Stream.scan(Stream.fromQueue(stale), Function.constant(0), Number.increment);
            yield* Stream.zipLatest(changes, repaints).pipe(
                Stream.mapAccum(
                    (): readonly unknown[] => [],
                    (drawn, [{ scene, focus, emphasis, dimmed }, repaint]) => {
                        const next = [scene, emphasis, dimmed, repaint];
                        return [next, [{ focus, picture: next.every((part, index) => part === drawn[index]) ? undefined : { ...scene, nodes: new SceneSeries(scene.colors).dim(scene.nodes, emphasis, dimmed) } }]];
                    },
                ),
                Stream.runForEach(({ focus, picture }) =>
                    Effect.sync(() => {
                        UndefinedOr.map(picture, (next) => surface.render(next, { ariaLabel: '', tabIndex: -1 }));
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
