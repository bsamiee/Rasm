import { Stroke } from '@rasm/vector/painting/stroke';
import type { Path } from '@rasm/vector/path';
import type { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Region } from '@rasm/vector/region';
import { Array, Match, Number, Order, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Ink } from '#/rendering/ink';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = { x: { along: 'y', bounds: ['minX', 'maxX'] }, y: { along: 'x', bounds: ['minY', 'maxY'] } } as const satisfies Record<keyof Point, { readonly along: keyof Point; readonly bounds: readonly [keyof Box, keyof Box] }>;

// --- [TYPES] ---------------------------------------------------------------------------

type Axis = keyof typeof AXES;
type Line = { readonly axis: Axis; readonly start: Point; readonly end: Point; readonly opens: boolean; readonly closes: boolean };
type Edge = { readonly axis: Axis; readonly at: number; readonly span: readonly [number, number]; readonly inward: number };
type Knot = { readonly axis: Axis; readonly at: number; readonly target: number };

const Offset = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 / 2 }));

class PixelFit extends Schema.Class<PixelFit, { readonly brand: unique symbol }>('PixelFit')({ scale: Schema.Finite.check(Schema.isGreaterThan(0)), origin: Point, minimum: Schema.Int.check(Schema.isGreaterThan(0)) }) {
    static readonly Crispness = Schema.Struct({ edges: Offset, stems: Offset, aligned: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })) });

    crispness(ink: Ink, { tolerance = 2 ** -6 }: { readonly tolerance?: number } = {}): typeof PixelFit.Crispness.Type {
        const edges = edgesOf(ink.outline(), ink.roundoff).map(({ axis, at, span: [from, to] }) => ({ length: to - from, offset: offGrid(this.#pixel(axis, at)) }));
        const stems = [...ink.layers.filter(Ink.Layer.guards.Stroke).map(({ stroke }) => stroke.width), ...stemsOf(edgesOf(surfaceOf(ink), ink.roundoff), ink.roundoff).map(({ low, high }) => high.at - low.at)];
        return { edges: mean(edges.map(({ length, offset }) => [length, offset])) ?? 0, stems: mean(stems.map((width) => [1, offGrid(width * this.scale)])) ?? 0, aligned: mean(edges.map(({ length, offset }) => [length, offset <= tolerance ? 1 : 0])) ?? 1 };
    }

    apply(ink: Ink): Ink {
        const edges = edgesOf(surfaceOf(ink), ink.roundoff);
        const knots = [
            ...ink.layers.filter(Ink.Layer.guards.Stroke).flatMap(({ path, stroke }) => linesOf(path, ink.roundoff).flatMap((line) => this.#penKnots(line, stroke))),
            ...stemsOf(edges, ink.roundoff).flatMap(({ low, high }) => this.#stemKnots(low, high)),
            ...edges.map(({ axis, at }) => ({ axis, at, target: Math.round(this.#pixel(axis, at)) })),
        ];
        const warp = Record.map(AXES, (_, axis) => this.#warp(axis, knots, ink));
        const move = ({ x, y }: Point): Point => Point.of(warp.x(x), warp.y(y));
        return Ink.make({
            ...ink,
            layers: ink
                .mapStrokes((stroke) => Stroke.make({ ...stroke, width: this.#stem(stroke.width) / this.scale }))
                .layers.map((layer) =>
                    Match.value(layer).pipe(
                        Match.tag('Stroke', (stroked) => ({ ...stroked, path: stroked.path.map(move) })),
                        Match.orElse((surface) => ({ ...surface, region: Region.of(surface.region.path.map(move), surface.region.fillRule) })),
                    ),
                ),
        });
    }

    #pixel(axis: Axis, at: number): number {
        return (at - this.origin[axis]) * this.scale;
    }

    #stem(width: number): number {
        return Math.max(this.minimum, Math.round(width * this.scale));
    }

    #penKnots({ axis, start, end, opens, closes }: Line, { width, cap }: Stroke): readonly Knot[] {
        const { along } = AXES[axis];
        const half = this.#stem(width) / 2;
        const reach = cap === 'butt' ? 0 : Math.sign(end[along] - start[along]) * half;
        const knot = (on: Axis, at: number, offset: number): Knot => ({ axis: on, at, target: snap(this.#pixel(on, at), offset) });
        return [knot(axis, start[axis], -half), ...(opens ? [knot(along, start[along], -reach)] : []), ...(closes ? [knot(along, end[along], reach)] : [])];
    }

    #stemKnots(low: Edge, high: Edge): readonly Knot[] {
        const half = this.#stem(high.at - low.at) / 2;
        const center = snap((this.#pixel(low.axis, low.at) + this.#pixel(high.axis, high.at)) / 2, -half);
        return [
            { axis: low.axis, at: low.at, target: center - half },
            { axis: high.axis, at: high.at, target: center + half },
        ];
    }

    #warp(axis: Axis, knots: readonly Knot[], { canvas, roundoff }: Ink): (value: number) => number {
        const anchors = AXES[axis].bounds.map((bound): Knot => ({ axis, at: canvas[bound], target: this.#pixel(axis, canvas[bound]) }));
        const held = Array.dedupeWith([...anchors, ...knots.filter((knot) => knot.axis === axis)], (a, b) => Math.abs(a.at - b.at) <= roundoff);
        const [, settled] = Array.mapAccum(Array.sort(held, BY_POSITION), -Infinity, (floor, { at, target }) => {
            const placed = Number.clamp(target, { minimum: floor, maximum: anchors.find((anchor) => at <= anchor.at)?.target ?? Infinity });
            return [placed, { at, offset: (placed - this.#pixel(axis, at)) / this.scale }] as const;
        });
        const spans = Array.window(settled, 2);
        return (value) =>
            value +
            UndefinedOr.match(
                spans.find(([, above]) => value < above.at),
                { onUndefined: () => settled.at(-1)?.offset ?? 0, onDefined: ([below, above]) => below.offset + (Math.max(value - below.at, 0) * (above.offset - below.offset)) / (above.at - below.at) },
            );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BY_POSITION = Order.mapInput(Order.Number, ({ at }: { readonly at: number }) => at);

const snap = (at: number, reach: number): number => Math.round(at + reach) - reach;

const offGrid = (at: number): number => Math.abs(at - Math.round(at));

const mean = (weighted: readonly (readonly [weight: number, value: number])[]): number | undefined => {
    const total = Number.sumAll(weighted.map(([weight]) => weight));
    return total > 0 ? Number.sumAll(weighted.map(([weight, value]) => weight * value)) / total : undefined;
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
                    const aligned = Struct.keys(AXES).filter((axis) => points.every((point) => Math.abs(point[axis] - start[axis]) <= roundoff) && Math.abs(end[AXES[axis].along] - start[AXES[axis].along]) > roundoff);
                    return aligned.map((axis) => ({ axis, start, end, opens: !closed && index === 0, closes: !closed && index === curves.length - 1 }));
                },
            }),
        ),
    );

const edgesOf = (region: Region, roundoff: number): readonly Edge[] => {
    const orientation = Math.sign(region.path.signedArea());
    return linesOf(region.path, roundoff).map(({ axis, start, end }) => {
        const { along } = AXES[axis];
        return { axis, at: start[axis], span: [Math.min(start[along], end[along]), Math.max(start[along], end[along])], inward: Math.sign(Point.perpendicular(Point.subtract(end, start))[axis]) * orientation };
    });
};

const stemsOf = (edges: readonly Edge[], roundoff: number): readonly { readonly low: Edge; readonly high: Edge }[] =>
    Array.dedupeWith(
        edges
            .filter(({ inward }) => inward > 0)
            .flatMap((low) => {
                const facing = edges.filter((high) => high.axis === low.axis && high.inward < 0 && high.at - low.at > roundoff && Math.min(low.span[1], high.span[1]) - Math.max(low.span[0], high.span[0]) > roundoff);
                return Array.isArrayNonEmpty(facing) ? [{ low, high: Array.min(facing, BY_POSITION) }] : [];
            }),
        (a, b) => a.low.axis === b.low.axis && Math.abs(a.low.at - b.low.at) <= roundoff && Math.abs(a.high.at - b.high.at) <= roundoff,
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { PixelFit };
