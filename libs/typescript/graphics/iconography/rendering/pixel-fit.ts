import { Stroke } from '@rasm/vector/painting/stroke';
import type { Path } from '@rasm/vector/path';
import type { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Effect, Match, Number, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Ink } from '#/rendering/ink';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = { x: { direction: 'y', bounds: ['minX', 'maxX'] }, y: { direction: 'x', bounds: ['minY', 'maxY'] } } as const satisfies Record<keyof Point, { readonly direction: keyof Point; readonly bounds: readonly [keyof Box, keyof Box] }>;

const CAP_REACH = { butt: 0, round: 1, square: 1 } as const satisfies Record<typeof Path.Cap.Type, number>;

// --- [TYPES] ---------------------------------------------------------------------------

type Axis = keyof typeof AXES;
type Line = { readonly axis: Axis; readonly start: Point; readonly end: Point; readonly isFirst: boolean; readonly isLast: boolean };
type Edge = { readonly axis: Axis; readonly position: number; readonly span: readonly [number, number]; readonly inward: number };
type Knot = { readonly axis: Axis; readonly position: number; readonly target: number };

const Offset = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 / 2 }));

class PixelFit extends Schema.Class<PixelFit, { readonly brand: unique symbol }>('PixelFit')({
    scale: Schema.Finite.check(Schema.isGreaterThan(0)),
    origin: Point,
    minimumStemWidth: Schema.Int.check(Schema.isGreaterThan(0)).pipe(Schema.withDecodingDefaultKey(Effect.succeed(1)), Schema.withConstructorDefault(Effect.succeed(1))),
}) {
    static readonly Crispness = Schema.Struct({ edges: Offset, stems: Offset, aligned: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) });

    crispness(ink: Ink, { tolerance = 2 ** -6 }: { readonly tolerance?: number } = {}): typeof PixelFit.Crispness.Type {
        const edges = edgesOf(ink.outline(), ink.roundoff).map(({ axis, position, span: [from, to] }) => ({ length: to - from, offset: offGrid(this.#pixel(axis, position)) }));
        const stems = [...ink.layers.filter(Ink.Layer.guards.Stroke).map(({ stroke }) => stroke.width), ...stemsOf(edgesOf(surfaceOf(ink), ink.roundoff), ink.roundoff).map(({ low, high }) => high.position - low.position)];
        return { edges: mean(edges.map(({ length, offset }) => [length, offset])) ?? 0, stems: mean(stems.map((width) => [1, offGrid(width * this.scale)])) ?? 0, aligned: mean(edges.map(({ length, offset }) => [length, offset <= tolerance ? 1 : 0])) ?? 1 };
    }

    apply(ink: Ink): Ink {
        const edges = edgesOf(surfaceOf(ink), ink.roundoff);
        const knots = [
            ...ink.layers.filter(Ink.Layer.guards.Stroke).flatMap(({ path, stroke }) => linesOf(path, ink.roundoff).flatMap((line) => this.#penKnots(line, stroke))),
            ...stemsOf(edges, ink.roundoff).flatMap(({ low, high }) => this.#stemKnots(low, high)),
            ...edges.map(({ axis, position }) => ({ axis, position, target: Math.round(this.#pixel(axis, position)) })),
        ];
        const warp = Record.map(AXES, (_, axis) => this.#warp(axis, knots, ink));
        const move = ({ x, y }: Point): Point => Point.of(warp.x(x), warp.y(y));
        return Ink.make({
            ...ink,
            layers: ink
                .mapStrokes((stroke) => Stroke.make({ ...stroke, width: this.#stem(stroke.width) / this.scale }))
                .layers.map((layer) =>
                    Match.value(layer).pipe(
                        Match.tag('Stroke', (strokeLayer) => ({ ...strokeLayer, path: strokeLayer.path.map(move) })),
                        Match.orElse((surface) => ({ ...surface, region: Region.of(surface.region.path.map(move), surface.region.fillRule) })),
                    ),
                ),
        });
    }

    #pixel(axis: Axis, position: number): number {
        return (position - this.origin[axis]) * this.scale;
    }

    #stem(width: number): number {
        return Math.max(this.minimumStemWidth, Math.round(width * this.scale));
    }

    #penKnots({ axis, start, end, isFirst, isLast }: Line, { width, cap }: Stroke): readonly Knot[] {
        const { direction } = AXES[axis];
        const half = this.#stem(width) / 2;
        const reach = CAP_REACH[cap] * Math.sign(end[direction] - start[direction]) * half;
        const knot = (knotAxis: Axis, position: number, offset: number): Knot => ({ axis: knotAxis, position, target: snap(this.#pixel(knotAxis, position), offset) });
        return [knot(axis, start[axis], -half), ...(isFirst ? [knot(direction, start[direction], -reach)] : []), ...(isLast ? [knot(direction, end[direction], reach)] : [])];
    }

    #stemKnots(low: Edge, high: Edge): readonly Knot[] {
        const half = this.#stem(high.position - low.position) / 2;
        const center = snap((this.#pixel(low.axis, low.position) + this.#pixel(high.axis, high.position)) / 2, -half);
        return [
            { axis: low.axis, position: low.position, target: center - half },
            { axis: high.axis, position: high.position, target: center + half },
        ];
    }

    #warp(axis: Axis, knots: readonly Knot[], { canvas, roundoff }: Ink): (value: number) => number {
        const anchors = AXES[axis].bounds.map((bound): Knot => ({ axis, position: canvas[bound], target: this.#pixel(axis, canvas[bound]) }));
        const axisKnots = Array.dedupeWith([...anchors, ...knots.filter((knot) => knot.axis === axis)], (a, b) => Math.abs(a.position - b.position) <= roundoff);
        const [, offsets] = Array.mapAccum(Array.sort(axisKnots, BY_POSITION), -Infinity, (floor, { position, target }) => {
            const pixel = Number.clamp(target, { minimum: floor, maximum: anchors.find((anchor) => position <= anchor.position)?.target ?? Infinity });
            return [pixel, { position, offset: (pixel - this.#pixel(axis, position)) / this.scale }] as const;
        });
        const spans = Array.window(offsets, 2);
        return (value) =>
            value +
            UndefinedOr.match(
                spans.find(([, above]) => value < above.position),
                { onUndefined: () => offsets.at(-1)?.offset ?? 0, onDefined: ([below, above]) => below.offset + (Math.max(value - below.position, 0) * (above.offset - below.offset)) / (above.position - below.position) },
            );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_POSITION = Order.Struct({ position: Order.Number });

const snap = (position: number, reach: number): number => Math.round(position + reach) - reach;

const offGrid = (position: number): number => Math.abs(position - Math.round(position));

const mean = (samples: readonly (readonly [weight: number, value: number])[]): number | undefined => {
    const total = Number.sumAll(samples.map(([weight]) => weight));
    return total > 0 ? Number.sumAll(samples.map(([weight, value]) => weight * value)) / total : undefined;
};

const surfaceOf = (ink: Ink): Region => Ink.make({ ...ink, layers: ink.layers.filter(Ink.Layer.isAnyOf(['Fill', 'Text'])) }).outline();

const linesOf = (path: Path, roundoff: number): readonly Line[] =>
    Array.zip(path.contours, path.toBeziers()).flatMap(([{ closed }, curves]) =>
        curves.flatMap((curve, index) =>
            Array.match(curve.map(Point.fromTuple), {
                onEmpty: () => [],
                onNonEmpty: (points) => {
                    const start = Array.headNonEmpty(points);
                    const end = Array.lastNonEmpty(points);
                    const axes = Struct.keys(AXES).filter((axis) => points.every((point) => Math.abs(point[axis] - start[axis]) <= roundoff) && Math.abs(end[AXES[axis].direction] - start[AXES[axis].direction]) > roundoff);
                    return axes.map((axis) => ({ axis, start, end, isFirst: !closed && index === 0, isLast: !closed && index === curves.length - 1 }));
                },
            }),
        ),
    );

const edgesOf = (region: Region, roundoff: number): readonly Edge[] => {
    const orientation = Math.sign(region.path.signedArea());
    return linesOf(region.path, roundoff).map(({ axis, start, end }) => {
        const { direction } = AXES[axis];
        return { axis, position: start[axis], span: [Math.min(start[direction], end[direction]), Math.max(start[direction], end[direction])], inward: Math.sign(Point.perpendicular(Point.subtract(end, start))[axis]) * orientation };
    });
};

const stemsOf = (edges: readonly Edge[], roundoff: number): readonly { readonly low: Edge; readonly high: Edge }[] =>
    Array.dedupeWith(
        edges
            .filter(({ inward }) => inward > 0)
            .flatMap((low) => {
                const opposites = edges.filter((high) => high.axis === low.axis && high.inward < 0 && high.position - low.position > roundoff && Math.min(low.span[1], high.span[1]) - Math.max(low.span[0], high.span[0]) > roundoff);
                return Array.isArrayNonEmpty(opposites) ? [{ low, high: Array.min(opposites, BY_POSITION) }] : [];
            }),
        (a, b) => a.low.axis === b.low.axis && Math.abs(a.low.position - b.low.position) <= roundoff && Math.abs(a.high.position - b.high.position) <= roundoff,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { PixelFit };
