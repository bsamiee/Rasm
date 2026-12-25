import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Effect, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { PanZoomArea } from '#/pan-zoom/area';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ label: Schema.NonEmptyString, bounds: Box, margin: Box.Extent.pipe(Schema.withConstructorDefault(Effect.succeed(0))) });

const Message = UiSchema.TaggedEnum({ PressedMap: { center: Point } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Pointer = Mount.makeStream('PanZoomOverview', {}, (node: HTMLElement) =>
    Move.stream(node, { threshold: 0 }).pipe(
        Stream.flatMap((event) => Stream.fromIterable(Move.Event.isAnyOf(['Started', 'Moved'])(event) ? [event] : [])),
        Stream.flatMap(({ x, y }) => {
            const screenToDrawing = node.querySelector('svg')?.getScreenCTM()?.inverse();
            return Stream.fromIterable(screenToDrawing === undefined ? [] : [new DOMPoint(x, y).matrixTransform(screenToDrawing)]);
        }),
        Stream.map(({ x, y }) => Message.PressedMap({ center: Point.of(x, y) })),
    ),
);

const PanZoomOverview = Object.assign(
    Html.component({ name: 'PanZoomOverview', props: Options, model: Schema.Null, message: Message, reads: { area: { provider: PanZoomArea.Key } } }).make({
        init: () => null,
        update: { PressedMap: ($, { center }) => $.send(PanZoomArea.Key, PanZoomArea.Message.Centered({ center })) },
        parts: (p) => {
            const { label, bounds, margin } = p.props;
            const { transform, viewport } = p.reads.area;
            const visible = Box.around(Point.zero, viewport.width / transform.scale, viewport.height / transform.scale);
            return {
                map: p.part('div', (b) => b.attrs({ 'data-pan-zoom-overview': '', role: 'img', 'aria-label': label }).onMount(Pointer())),
                plane: p.part('svg', (b) => b.attrs({ viewBox: bounds.pad(margin).toViewBox(), preserveAspectRatio: 'xMidYMid meet', width: '100%', height: '100%' })),
                view: p.part('rect', (b) => b.attrs({ 'data-pan-zoom-view': '', x: `${visible.x}`, y: `${visible.y}`, width: `${visible.width}`, height: `${visible.height}`, transform: `translate(${transform.center.x} ${transform.center.y}) rotate(${(-transform.angle * 180) / Math.PI})` })),
            };
        },
    }),
    { Options },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoomOverview };
