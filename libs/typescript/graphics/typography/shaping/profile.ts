import { Array, Data, Option, Order, Struct, UndefinedOr } from 'effect';
import type { SvgPathCommand } from 'harfbuzzjs';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

interface Point {
    readonly x: number;
    readonly y: number;
}
type Side = 'left' | 'right';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ORIGIN: Point = { x: 0, y: 0 };

// --- [MODELS] --------------------------------------------------------------------------

class Profile extends Data.Class<{
    readonly left: ReadonlyMap<number, number>;
    readonly right: ReadonlyMap<number, number>;
    readonly advance: number;
    readonly bandsPerEm: number;
}> {
    static readonly outline = (commands: readonly SvgPathCommand[]) => {
        const [, drawn] = Array.mapAccum(commands, { cursor: ORIGIN, start: ORIGIN, contour: 0 }, ({ cursor, start, contour }, { type, values }) => {
            const points = Array.chunksOf(values, 2).map(([x, y = 0]) => ({ x, y }));
            const end = Option.getOrElse(Array.last(points), () => start);
            const moving = type === 'M';
            const next = moving ? contour + 1 : contour;
            return [
                { cursor: end, start: moving ? end : start, contour: next },
                { contour: next, segments: moving ? [] : Array.window([cursor, ...flattened([cursor, ...Array.dropRight(points, 1), end])], 2) },
            ];
        });
        return [...Map.groupBy(drawn, Struct.get('contour')).values()].map((strokes) => strokes.flatMap(Struct.get('segments')));
    };
    static readonly of = (shaped: ShapedText, outline: (glyph: number) => ReturnType<typeof Profile.outline>, { unitsPerEm, bandsPerEm = unitsPerEm, scale = 1, slant = 0 }: { readonly unitsPerEm: number; readonly bandsPerEm?: number; readonly scale?: number; readonly slant?: number }) => {
        const [, placed] = Array.mapAccum(shaped.glyphs, ORIGIN, (pen, { glyph, xAdvance, yAdvance, xOffset, yOffset, scale: stretch }) => {
            const at = ({ x, y }: Point): Point => ({ x: ((x * stretch + y * slant) / unitsPerEm + pen.x + xOffset) * scale, y: (y / unitsPerEm + pen.y + yOffset) * scale * bandsPerEm });
            return [{ x: pen.x + xAdvance, y: pen.y + yAdvance }, outline(glyph).flatMap((contour) => contour.flatMap(([from, to]) => crossings(at(from), at(to))))];
        });
        const bands = [...Map.groupBy(placed.flat(), Struct.get('band'))];
        return new Profile({
            left: new Map(bands.map(([band, rows]) => [band, Math.min(...rows.map(Struct.get('left')))])),
            right: new Map(bands.map(([band, rows]) => [band, Math.max(...rows.map(Struct.get('right')))])),
            advance: shaped.advance * scale,
            bandsPerEm,
        });
    };
    static readonly gaps = (left: Profile, right: Profile, { following, rise }: { readonly following: Side; readonly rise: number }): ReadonlyMap<number, number> => {
        const [lifted, raised] = following === 'left' ? [rise, 0] : [0, rise];
        return new Map(Array.flatMapNullishOr(Array.fromIterable(left.right), ([band, edge]) => UndefinedOr.map(right.left.get(band + lifted - raised), (facing) => [band + lifted, left.advance + facing - edge] as const)));
    };

    bounded(side: Side, { slant, top, foot }: { readonly slant: number; readonly top: number; readonly foot: number }) {
        const sign = side === 'left' ? 1 : -1;
        const [low, high] = [foot * this.bandsPerEm, top * this.bandsPerEm];
        const line = Array.range(Math.floor(low), Math.ceil(high))
            .filter((band) => low <= band && band < high)
            .map((band) => [band, (sign * slant * (band - low)) / (high - low)] as const);
        const edge = this[side];
        const touching = Array.flatMapNullishOr(line, ([band, x]) => UndefinedOr.map(edge.get(band), (inked) => sign * (inked - x)));
        return Option.match(Option.liftPredicate(touching, Array.isArrayNonEmpty), {
            onNone: () => this,
            onSome: (offsets) => {
                const offset = sign * Array.min(offsets, Order.Number);
                const moved = new Map([...edge, ...line.map(([band, x]) => [band, offset + x] as const)]);
                return new Profile({ ...this, ...(side === 'left' ? { left: moved } : { right: moved }) });
            },
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const deviation = (curve: readonly Point[]) => {
    const wangDivisor = 8;
    const bendPoints = 3;
    const degree = curve.length - 1;
    return (Math.max(0, ...Array.window(curve, bendPoints).map(([a, b, c]) => Math.hypot(a.x - 2 * b.x + c.x, a.y - 2 * b.y + c.y))) * degree * (degree - 1)) / wangDivisor;
};
const halves = (curve: readonly Point[]) => {
    const levels = Array.unfold(curve, (level) => Option.liftPredicate([level, Array.window(level, 2).map(([a, b]) => ({ x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 }))] as const, () => Array.isReadonlyArrayNonEmpty(level)));
    return [Array.getSomes(levels.map(Array.head)), Array.reverse(Array.getSomes(levels.map(Array.last)))];
};
const flattened = (curve: readonly Point[]): readonly Point[] => {
    const tolerance = 0.5;
    return deviation(curve) <= tolerance ? Array.takeRight(curve, 1) : halves(curve).flatMap((half) => flattened(half));
};
const crossing = (band: number, entry: number, exit: number) => ({ band, left: Math.min(entry, exit), right: Math.max(entry, exit) });
const crossings = (from: Point, to: Point) => {
    const [low, high] = [Math.min(from.y, to.y), Math.max(from.y, to.y)];
    const at = (y: number) => from.x + ((to.x - from.x) * (y - from.y)) / (to.y - from.y);
    return low === high ? [crossing(Math.floor(low), from.x, to.x)] : Array.range(Math.floor(low), Math.ceil(high) - 1).map((band) => crossing(band, at(Math.max(low, band)), at(Math.min(high, band + 1))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
