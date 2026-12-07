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
    static readonly traceOutline = (font: Font, glyph: number): readonly (readonly Point[])[] => {
        const funcs = DRAW.getOrInsertComputed('funcs', () => {
            const created = new DrawFuncs();
            created.setMoveToFunc((x, y, data) => {
                Option.match(OutlineTrace.from(data), { onNone: Function.constVoid, onSome: (trace) => trace.contours.push([[x, y]]) });
            });
            created.setLineToFunc((x, y, data) => {
                lastContour(data).pipe(
                    Option.filter((c) => c.at(-1)?.[0] !== x || c.at(-1)?.[1] !== y),
                    Option.match({ onNone: Function.constVoid, onSome: (c) => c.push([x, y]) }),
                );
            });
            created.setQuadraticToFunc((cx, cy, x, y, data) => appendCurve(data, [cx, cy], [x, y]));
            created.setCubicToFunc((...[c1x, c1y, c2x, c2y, x, y, data]) => appendCurve(data, [c1x, c1y], [c2x, c2y], [x, y]));
            created.setClosePathFunc((data) => {
                lastContour(data).pipe(
                    Option.flatMap((c) => Option.all({ c: Option.some(c), s: Option.fromUndefinedOr(c.at(0)), e: Option.fromUndefinedOr(c.at(-1)) })),
                    Option.filter(({ s, e }) => e[0] !== s[0] || e[1] !== s[1]),
                    Option.match({ onNone: Function.constVoid, onSome: ({ c, s }) => c.push(s) }),
                );
            });
            return created;
        });
        return OUTLINES.getOrInsertComputed(font, () => new Map()).getOrInsertComputed(glyph, () => {
            const trace = new OutlineTrace();
            font.drawGlyph(glyph, funcs, trace);
            return trace.contours.filter((contour) => contour.length >= 2);
        });
    };
    static readonly of = (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm' | 'metrics'>, { bandsPerEm = face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const slant = Math.tan((face.metrics.italicAngle * Math.PI) / 180);
        const [, segments] = Array.mapAccum(shaped.glyphs, ORIGIN, (pen, placed) => [
            [pen[0] + placed.xAdvance, pen[1] + placed.yAdvance] as const,
            Profile.traceOutline(face.font, placed.glyph).flatMap((contour) =>
                Array.window(
                    contour.map(([x, y]): Point => [((x * placed.scale + y * slant) / face.unitsPerEm + pen[0] + placed.xOffset) * scale, (y / face.unitsPerEm + pen[1] + placed.yOffset) * scale * bandsPerEm]),
                    2,
                ),
            ),
        ]);
        const hits = segments.flat().flatMap(([from, to]) => {
            const [low, high] = [Math.min(from[1], to[1]), Math.max(from[1], to[1])];
            const at = (y: number) => from[0] + ((to[0] - from[0]) * (y - from[1])) / (to[1] - from[1]);
            return low === high ? [crossing(Math.floor(low), from[0], to[0])] : Array.range(Math.floor(low), Math.ceil(high) - 1).map((band) => crossing(band, at(Math.max(low, band)), at(Math.min(high, band + 1))));
        });
        const reduced = [...Map.groupBy(hits, Struct.get('band')).entries()].map(([band, rows]) => [band, BAND_BOUNDS.combineAll(rows)] as const);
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
                    ...splitByDeviationFromStraightLine(curve, 0.5)
                        .slice(1)
                        .map(flow(evaluate(curve), ([x = 0, y = 0]): Point => [x, y])),
                );
            },
        }),
    );
const crossing = (band: number, entry: number, exit: number) => ({ band, left: Math.min(entry, exit), right: Math.max(entry, exit) });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
