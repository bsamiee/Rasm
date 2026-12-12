import { Stroke } from '@rasm/vector/painting/stroke';
import { Path } from '@rasm/vector/path';
import type { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Match, Number, Option, Order, Record, Schema, Struct } from 'effect';
import { Frame } from '#/rendition/frame';
import { Ink } from '#/rendition/ink';

// --- [TYPES] ---------------------------------------------------------------------------

type Axis = keyof typeof AXES;
type Edge = { readonly axis: Axis; readonly at: number; readonly span: readonly [number, number]; readonly inward: number };
type Knot = { readonly axis: Axis; readonly at: number; readonly target: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const AXES = {
    x: { along: 'y', bounds: ['minX', 'maxX'] },
    y: { along: 'x', bounds: ['minY', 'maxY'] },
} as const satisfies Record<keyof Point, { readonly along: keyof Point; readonly bounds: readonly [keyof Box, keyof Box] }>;
const CAP_REACH = { butt: 0, round: 1 / 2, square: 1 / 2 } as const satisfies Record<typeof Path.Cap.Type, number>;
const F26DOT6 = 2 ** -6;

// --- [MODELS] --------------------------------------------------------------------------

const Offset = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 / 2 }));

class Crispness extends Schema.Opaque<Crispness>()(Schema.Struct({ edges: Offset, stems: Offset, aligned: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) })) {}

class PixelFit extends Schema.Class<PixelFit, { readonly brand: unique symbol }>('PixelFit')({
    scale: Schema.Finite.check(Schema.isGreaterThan(0)),
    origin: Point,
    minimum: Frame.Fit.cases.Snapped.fields.minimum,
}) {
    // --- [SCHEMAS]

    static readonly Crispness = Crispness;

    // --- [MEASUREMENTS]

    crispness(ink: Ink): Crispness {
        const roundoff = Path.Tolerance.binary32(ink.canvas.reach);
        const edges = edgesOf(ink.outline(), roundoff).map(({ axis, at, span: [from, to] }) => ({ length: to - from, offset: offGrid(pixel(this, axis, at)) }));
        const stems = [...ink.layers.filter(Ink.Layer.guards.Stroke).map(({ stroke }) => stroke.width), ...stemsOf(edgesOf(surfaceOf(ink), roundoff), roundoff).map(({ low, high }) => high.at - low.at)];
        return {
            edges: Option.getOrElse(mean(edges.map(({ length, offset }) => [length, offset])), () => 0),
            stems: Option.getOrElse(mean(stems.map((width) => [1, offGrid(width * this.scale)])), () => 0),
            aligned: Option.getOrElse(mean(edges.map(({ length, offset }) => [length, offset <= F26DOT6 ? 1 : 0])), () => 1),
        };
    }

    // --- [TRANSFORMS]

    apply(ink: Ink): Ink {
        const roundoff = Path.Tolerance.binary32(ink.canvas.reach);
        const edges = edgesOf(surfaceOf(ink), roundoff);
        const knots: readonly Knot[] = [
            ...ink.layers.filter(Ink.Layer.guards.Stroke).flatMap(({ path, stroke }) => {
                const width = stemOf(this, stroke.width);
                return Array.zip(path.contours, linesOf(path, roundoff)).flatMap(([{ closed }, lines]) => {
                    const tips = Array.match(closed ? [] : lines, {
                        onEmpty: () => [],
                        onNonEmpty: (open) => {
                            const first = Array.headNonEmpty(open);
                            const last = Array.lastNonEmpty(open);
                            return [
                                { aligned: first.aligned, tip: first.start, from: first.end },
                                { aligned: last.aligned, tip: last.end, from: last.start },
                            ];
                        },
                    });
                    return [
                        ...lines.flatMap(({ start, aligned }) =>
                            aligned.pipe(
                                Option.map((axis) => ({ axis, at: start[axis], target: snap(pixel(this, axis, start[axis]), -width / 2) })),
                                Option.toArray,
                            ),
                        ),
                        ...tips.flatMap(({ aligned, tip, from }) =>
                            aligned.pipe(
                                Option.map((axis) => {
                                    const { along } = AXES[axis];
                                    return { axis: along, at: tip[along], target: snap(pixel(this, along, tip[along]), Math.sign(tip[along] - from[along]) * CAP_REACH[stroke.cap] * width) };
                                }),
                                Option.toArray,
                            ),
                        ),
                    ];
                });
            }),
            ...stemsOf(edges, roundoff).flatMap(({ low, high }) => {
                const width = stemOf(this, high.at - low.at);
                const center = snap((pixel(this, low.axis, low.at) + pixel(this, high.axis, high.at)) / 2, -width / 2);
                return [
                    { axis: low.axis, at: low.at, target: center - width / 2 },
                    { axis: high.axis, at: high.at, target: center + width / 2 },
                ];
            }),
            ...edges.map(({ axis, at }) => ({ axis, at, target: Math.round(pixel(this, axis, at)) })),
        ];
        const shift = Record.map(AXES, ({ bounds }, axis) => {
            const anchors = bounds.map((bound): Knot => ({ axis, at: ink.canvas[bound], target: pixel(this, axis, ink.canvas[bound]) }));
            const held = Array.sortWith(
                Array.dedupeWith([...anchors, ...knots.filter((knot) => knot.axis === axis)], (a, b) => Math.abs(a.at - b.at) <= roundoff),
                (knot: Knot) => knot.at,
                Order.Number,
            );
            const [, settled] = Array.mapAccum(held, -Infinity, (floor, { at, target }) => {
                const placed = Number.clamp(target, {
                    minimum: floor,
                    maximum: Array.findFirst(anchors, (anchor) => at <= anchor.at).pipe(
                        Option.map(Struct.get('target')),
                        Option.getOrElse(() => Infinity),
                    ),
                });
                return [placed, { at, offset: (placed - pixel(this, axis, at)) / this.scale }] as const;
            });
            const spans = Array.window(settled, 2);
            return (value: number): number =>
                value +
                Array.findFirst(spans, ([, above]) => value < above.at).pipe(
                    Option.match({
                        onNone: () =>
                            Array.last(settled).pipe(
                                Option.map(Struct.get('offset')),
                                Option.getOrElse(() => 0),
                            ),
                        onSome: ([below, above]) => (value <= below.at ? below.offset : below.offset + ((value - below.at) * (above.offset - below.offset)) / (above.at - below.at)),
                    }),
                );
        });
        const move = ({ x, y }: Point): Point => Point.of(shift.x(x), shift.y(y));
        return Ink.make({
            canvas: ink.canvas,
            layers: ink
                .mapStrokes((stroke) => Stroke.make({ ...stroke, width: stemOf(this, stroke.width) / this.scale }))
                .layers.map((layer) =>
                    Match.value(layer).pipe(
                        Match.tag('Stroke', (stroked) => ({ ...stroked, path: stroked.path.map(move) })),
                        Match.orElse((surface) => ({ ...surface, region: Region.of(surface.region.path.map(move), surface.region.fillRule) })),
                    ),
                ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixel = ({ origin, scale }: PixelFit, axis: Axis, at: number): number => (at - origin[axis]) * scale;

const stemOf = ({ minimum, scale }: PixelFit, width: number): number => Math.max(minimum, Math.round(width * scale));

const snap = (at: number, reach: number): number => Math.round(at + reach) - reach;

const offGrid = (at: number): number => Math.abs(at - Math.round(at));

const mean = (weighted: readonly (readonly [weight: number, value: number])[]): Option.Option<number> => Option.map(Option.liftPredicate(Number.sumAll(weighted.map(([weight]) => weight)), Number.isGreaterThan(0)), (total) => Number.sumAll(weighted.map(([weight, value]) => weight * value)) / total);

const surfaceOf = (ink: Ink): Region => Ink.make({ canvas: ink.canvas, layers: ink.layers.filter(Ink.Layer.isAnyOf(['Fill', 'Text'])) }).outline();

const linesOf = (path: Path, roundoff: number) =>
    path.toBeziers().map((curves) =>
        curves.flatMap((curve) =>
            Array.match(curve.map(Point.fromTuple), {
                onEmpty: () => [],
                onNonEmpty: (points) => {
                    const start = Array.headNonEmpty(points);
                    const end = Array.lastNonEmpty(points);
                    return [{ start, end, aligned: Array.findFirst(Struct.keys(AXES), (axis) => points.every((point) => Math.abs(point[axis] - start[axis]) <= roundoff) && Math.abs(end[AXES[axis].along] - start[AXES[axis].along]) > roundoff) }];
                },
            }),
        ),
    );

const edgesOf = (region: Region, roundoff: number): readonly Edge[] => {
    const orientation = Math.sign(region.path.signedArea());
    return linesOf(region.path, roundoff)
        .flat()
        .flatMap(({ start, end, aligned }) =>
            aligned.pipe(
                Option.map((axis): Edge => {
                    const { along } = AXES[axis];
                    return { axis, at: start[axis], span: [Math.min(start[along], end[along]), Math.max(start[along], end[along])], inward: Math.sign(Point.perpendicular(Point.subtract(end, start))[axis]) * orientation };
                }),
                Option.toArray,
            ),
        );
};

const stemsOf = (edges: readonly Edge[], roundoff: number): readonly { readonly low: Edge; readonly high: Edge }[] =>
    Array.dedupeWith(
        edges
            .filter(({ inward }) => inward > 0)
            .flatMap((low) =>
                Array.match(
                    edges.filter((high) => high.axis === low.axis && high.inward < 0 && high.at - low.at > roundoff && Math.min(low.span[1], high.span[1]) - Math.max(low.span[0], high.span[0]) > roundoff),
                    {
                        onEmpty: () => [],
                        onNonEmpty: (facing) => [
                            {
                                low,
                                high: Array.min(
                                    facing,
                                    Order.mapInput(Order.Number, (edge: Edge) => edge.at),
                                ),
                            },
                        ],
                    },
                ),
            ),
        (a, b) => a.low.axis === b.low.axis && Math.abs(a.low.at - b.low.at) <= roundoff && Math.abs(a.high.at - b.high.at) <= roundoff,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { PixelFit };
