import { Array, Data, Function, flow, Number, Option, Order, Record, Result, Struct } from 'effect';
import { evaluate, splitByDeviationFromStraightLine } from 'flo-bezier3';
import { DrawFuncs, type Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import type { ShapedText } from '#/shaping/shaped-text';
import type { Direction } from '#/text/direction';

// --- [TYPES] ---------------------------------------------------------------------------

type Point = readonly [x: number, y: number];
type Side = ReturnType<typeof Direction.toPhysical>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN: Point = [0, 0];
const TOLERANCE = 0.5;
const SIDE_SIGN = { left: 1, right: -1 } as const satisfies Record<Side, number>;
const FOLLOWING_RISE = { left: { lifted: 1, raised: 0 }, right: { lifted: 0, raised: 1 } } as const satisfies Record<Side, { readonly lifted: number; readonly raised: number }>;
const BAND_BOUNDS = Struct.makeReducer({ left: Number.ReducerMin, right: Number.ReducerMax });
const OUTLINES = new WeakMap<Font, Map<number, readonly (readonly Point[])[]>>();

// --- [MODELS] --------------------------------------------------------------------------

class OutlineTrace {
    static readonly from = (data: unknown): Option.Option<OutlineTrace> => Option.liftPredicate(data, (value): value is OutlineTrace => value instanceof OutlineTrace);

    readonly contours: Point[][] = [];
}

class Profile extends Data.Class<{
    readonly left: ReadonlyMap<number, number>;
    readonly right: ReadonlyMap<number, number>;
    readonly advance: number;
    readonly bandsPerEm: number;
}> {
    static readonly traceOutline = (font: Font, glyph: number): readonly (readonly Point[])[] =>
        OUTLINES.getOrInsertComputed(font, () => new Map()).getOrInsertComputed(glyph, () => {
            const trace = new OutlineTrace();
            font.drawGlyph(glyph, DRAW_FUNCS, trace);
            return trace.contours.filter((contour) => contour.length >= 2);
        });
    static readonly of = (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm' | 'metrics'>, { bandsPerEm = face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const { unitsPerEm } = face;
        const slant = Math.tan((face.metrics.italicAngle * Math.PI) / 180);
        const [, glyphHits] = Array.mapAccum(shaped.glyphs, ORIGIN, (pen, { glyph, xAdvance, yAdvance, xOffset, yOffset, scale: stretch }) => {
            const place = ([x, y]: Point): Point => [((x * stretch + y * slant) / unitsPerEm + pen[0] + xOffset) * scale, (y / unitsPerEm + pen[1] + yOffset) * scale * bandsPerEm];
            const hits = Profile.traceOutline(face.font, glyph).flatMap((contour) => Array.window(contour.map(place), 2).flatMap(crossings));
            return [[pen[0] + xAdvance, pen[1] + yAdvance] as const, hits];
        });
        const reduced = Map.groupBy(glyphHits.flat(), Struct.get('band'))
            .entries()
            .map(([band, rows]) => [band, BAND_BOUNDS.combineAll(rows)] as const)
            .toArray();
        return new Profile({
            left: new Map(reduced.map(([band, { left }]) => [band, left])),
            right: new Map(reduced.map(([band, { right }]) => [band, right])),
            advance: shaped.advance * scale,
            bandsPerEm,
        });
    };
    static readonly measureGaps = (left: Profile, right: Profile, { following, rise }: { readonly following: Side; readonly rise: number }): ReadonlyMap<number, number> => {
        const { lifted, raised } = Record.map(FOLLOWING_RISE[following], Number.multiply(rise));
        return new Map(
            Array.filterMap(left.right, ([band, edge]) => {
                const facing = right.left.get(band + lifted - raised);
                return facing === undefined ? Result.failVoid : Result.succeed([band + lifted, left.advance + facing - edge] as const);
            }),
        );
    };

    bound(side: Side, { slant, top, foot }: { readonly slant: number; readonly top: number; readonly foot: number }) {
        const sign = SIDE_SIGN[side];
        const [low, high] = [foot * this.bandsPerEm, top * this.bandsPerEm];
        const [first, last] = [Math.ceil(low), Math.ceil(high) - 1];
        const line = first <= last ? Array.range(first, last).map((band) => [band, (sign * slant * (band - low)) / (high - low)] as const) : [];
        const edge = this[side];
        const touching = Array.filterMap(line, ([band, x]) => {
            const inked = edge.get(band);
            return inked === undefined ? Result.failVoid : Result.succeed(sign * (inked - x));
        });
        return Array.match(touching, {
            onEmpty: () => this,
            onNonEmpty: (nonEmpty) => {
                const offset = sign * Array.min(nonEmpty, Order.Number);
                const moved = new Map([...edge, ...line.map(([band, x]) => [band, offset + x] as const)]);
                return new Profile({ ...this, [side]: moved });
            },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const asPoint = ([x = 0, y = 0]: readonly number[]): Point => [x, y];
const appendCurve = (contour: Point[] | undefined, ...controls: readonly Point[]) =>
    Option.fromUndefinedOr(contour).pipe(
        Option.flatMap((points) => Option.map(Option.fromUndefinedOr(points.at(-1)), (cursor) => ({ points, cursor }))),
        Option.filter(({ cursor }) => !controls.every(([x, y]) => x === cursor[0] && y === cursor[1])),
        Option.match({
            onNone: Function.constVoid,
            onSome: ({ points, cursor }) => {
                const curve = [[cursor[0], cursor[1]], ...controls.map(([x, y]) => [x, y])];
                points.push(
                    ...splitByDeviationFromStraightLine(curve, TOLERANCE)
                        .slice(1)
                        .map(flow(evaluate(curve), asPoint)),
                );
            },
        }),
    );
const crossing = (band: number, entry: number, exit: number) => ({ band, left: Math.min(entry, exit), right: Math.max(entry, exit) });
const crossingBands = (from: Point, to: Point, low: number, high: number) => {
    const at = (y: number) => from[0] + ((to[0] - from[0]) * (y - from[1])) / (to[1] - from[1]);
    const [first, last] = [Math.floor(low), Math.ceil(high) - 1];
    return first <= last ? Array.range(first, last).map((band) => crossing(band, at(Math.max(low, band)), at(Math.min(high, band + 1)))) : [];
};
const crossings = ([from, to]: readonly [Point, Point]) => {
    const [low, high] = [Math.min(from[1], to[1]), Math.max(from[1], to[1])];
    return low === high ? [crossing(Math.floor(low), from[0], to[0])] : crossingBands(from, to, low, high);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const lastContour = (data: unknown): Option.Option<Point[]> => OutlineTrace.from(data).pipe(Option.flatMap((trace) => Option.fromUndefinedOr(trace.contours.at(-1))));

const DRAW_FUNCS = new DrawFuncs();
DRAW_FUNCS.setMoveToFunc((x, y, data) => {
    Option.match(OutlineTrace.from(data), { onNone: Function.constVoid, onSome: (trace) => trace.contours.push([[x, y]]) });
});
DRAW_FUNCS.setLineToFunc((x, y, data) => {
    lastContour(data).pipe(
        Option.filter((contour) => {
            const cursor = contour.at(-1);
            return cursor === undefined || cursor[0] !== x || cursor[1] !== y;
        }),
        Option.match({ onNone: Function.constVoid, onSome: (contour) => contour.push([x, y]) }),
    );
});
DRAW_FUNCS.setQuadraticToFunc((cx, cy, x, y, data) => {
    appendCurve(Option.getOrUndefined(lastContour(data)), [cx, cy], [x, y]);
});
DRAW_FUNCS.setCubicToFunc((...[c1x, c1y, c2x, c2y, x, y, data]) => {
    appendCurve(Option.getOrUndefined(lastContour(data)), [c1x, c1y], [c2x, c2y], [x, y]);
});
DRAW_FUNCS.setClosePathFunc((data) => {
    lastContour(data).pipe(
        Option.flatMap((contour) => Option.all({ contour: Option.some(contour), start: Option.fromUndefinedOr(contour.at(0)), cursor: Option.fromUndefinedOr(contour.at(-1)) })),
        Option.filter(({ start, cursor }) => cursor[0] !== start[0] || cursor[1] !== start[1]),
        Option.match({ onNone: Function.constVoid, onSome: ({ contour, start }) => contour.push(start) }),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
