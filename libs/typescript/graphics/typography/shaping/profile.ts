import { Array, Data, Function, flow, Number, Option, Order, Record, Result, Struct } from 'effect';
import { evaluate, splitByDeviationFromStraightLine } from 'flo-bezier3';
import { DrawFuncs, type Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

type Point = readonly [x: number, y: number];
type Side = 'left' | 'right';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN: Point = [0, 0];
const TOLERANCE = 0.5;
const SIDE_SIGN = { left: 1, right: -1 } as const satisfies Record<Side, number>;
const FOLLOWING_RISE = { left: { lifted: 1, raised: 0 }, right: { lifted: 0, raised: 1 } } as const satisfies Record<Side, { readonly lifted: number; readonly raised: number }>;
const BAND_BOUNDS = Struct.makeReducer({ left: Number.ReducerMin, right: Number.ReducerMax });
const OUTLINES = new WeakMap<Font, Map<number, readonly (readonly Point[])[]>>();
const DRAW = new Map<'funcs', DrawFuncs>();

// --- [MODELS] --------------------------------------------------------------------------

class OutlineTrace {
    static readonly from = (data: unknown): Option.Option<OutlineTrace> => Option.liftPredicate(data, (value): value is OutlineTrace => value instanceof OutlineTrace);
    readonly contours: Point[][] = [];
}
class Profile extends Data.Class<{ readonly left: ReadonlyMap<number, number>; readonly right: ReadonlyMap<number, number>; readonly advance: number; readonly bandsPerEm: number }> {
    static readonly traceOutline = (font: Font, glyph: number): readonly (readonly Point[])[] =>
        OUTLINES.getOrInsertComputed(font, () => new Map()).getOrInsertComputed(glyph, () => {
            const trace = new OutlineTrace();
            font.drawGlyph(glyph, drawFuncs(), trace);
            return trace.contours.filter((contour) => contour.length >= 2);
        });
    static readonly of = (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm' | 'metrics'>, { bandsPerEm = face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const slant = Math.tan((face.metrics.italicAngle * Math.PI) / 180);
        const [, glyphHits] = Array.mapAccum(shaped.glyphs, ORIGIN, (pen, { glyph, xAdvance, yAdvance, xOffset, yOffset, scale: stretch }) => {
            const place = ([x, y]: Point): Point => [((x * stretch + y * slant) / face.unitsPerEm + pen[0] + xOffset) * scale, (y / face.unitsPerEm + pen[1] + yOffset) * scale * bandsPerEm];
            return [[pen[0] + xAdvance, pen[1] + yAdvance] as const, Profile.traceOutline(face.font, glyph).flatMap((contour) => Array.window(contour.map(place), 2).flatMap(crossings))];
        });
        const reduced = [...Map.groupBy(glyphHits.flat(), Struct.get('band')).entries()].map(([band, rows]) => [band, BAND_BOUNDS.combineAll(rows)] as const);
        return new Profile({ left: new Map(reduced.map(([band, { left }]) => [band, left])), right: new Map(reduced.map(([band, { right }]) => [band, right])), advance: shaped.advance * scale, bandsPerEm });
    };
    static readonly measureGaps = (left: Profile, right: Profile, { following, rise }: { readonly following: Side; readonly rise: number }): ReadonlyMap<number, number> => {
        const { lifted, raised } = Record.map(FOLLOWING_RISE[following], Number.multiply(rise));
        return new Map(Array.filterMap(left.right, ([band, edge]) => Option.match(Option.fromUndefinedOr(right.left.get(band + lifted - raised)), { onNone: () => Result.failVoid, onSome: (facing) => Result.succeed([band + lifted, left.advance + facing - edge] as const) })));
    };

    bound(side: Side, { slant, top, foot }: { readonly slant: number; readonly top: number; readonly foot: number }) {
        const sign = SIDE_SIGN[side];
        const [low, high] = [foot * this.bandsPerEm, top * this.bandsPerEm];
        const [first, last] = [Math.ceil(low), Math.ceil(high) - 1];
        const line = first <= last ? Array.range(first, last).map((band) => [band, (sign * slant * (band - low)) / (high - low)] as const) : [];
        const edge = this[side];
        const touching = Array.filterMap(line, ([band, x]) => Option.match(Option.fromUndefinedOr(edge.get(band)), { onNone: () => Result.failVoid, onSome: (inked) => Result.succeed(sign * (inked - x)) }));
        return Array.match(touching, { onEmpty: () => this, onNonEmpty: (nonEmpty) => new Profile({ ...this, [side]: new Map([...edge, ...line.map(([band, x]) => [band, sign * Array.min(nonEmpty, Order.Number) + x] as const)]) }) });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const asPoint = ([x = 0, y = 0]: readonly number[]): Point => [x, y];
const lastContour = (data: unknown): Option.Option<Point[]> => OutlineTrace.from(data).pipe(Option.flatMap((trace) => Option.fromUndefinedOr(trace.contours.at(-1))));
const appendCurve = (data: unknown, ...controls: readonly Point[]) =>
    lastContour(data).pipe(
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
const drawFuncs = () =>
    DRAW.getOrInsertComputed('funcs', () => {
        const funcs = new DrawFuncs();
        funcs.setMoveToFunc((x, y, data) => {
            Option.match(OutlineTrace.from(data), { onNone: Function.constVoid, onSome: (trace) => trace.contours.push([[x, y]]) });
        });
        funcs.setLineToFunc((x, y, data) => {
            lastContour(data).pipe(
                Option.filter((c) => c.at(-1)?.[0] !== x || c.at(-1)?.[1] !== y),
                Option.match({ onNone: Function.constVoid, onSome: (c) => c.push([x, y]) }),
            );
        });
        funcs.setQuadraticToFunc((cx, cy, x, y, data) => appendCurve(data, [cx, cy], [x, y]));
        funcs.setCubicToFunc((...[c1x, c1y, c2x, c2y, x, y, data]) => appendCurve(data, [c1x, c1y], [c2x, c2y], [x, y]));
        funcs.setClosePathFunc((data) => {
            lastContour(data).pipe(
                Option.flatMap((c) => Option.all({ c: Option.some(c), s: Option.fromUndefinedOr(c.at(0)), e: Option.fromUndefinedOr(c.at(-1)) })),
                Option.filter(({ s, e }) => e[0] !== s[0] || e[1] !== s[1]),
                Option.match({ onNone: Function.constVoid, onSome: ({ c, s }) => c.push(s) }),
            );
        });
        return funcs;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
