import { Array, Data, flow, Number, Order, Record, Result, Struct } from 'effect';
import { evaluate, splitByDeviationFromStraightLine } from 'flo-bezier3';
import { DrawFuncs, type Font } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import type { ShapedText } from '#/shaping/shaped-text';
import type { Direction } from '#/style/direction';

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
const TRACED: Point[][] = [];

// --- [MODELS] --------------------------------------------------------------------------

class Profile extends Data.Class<{
    readonly left: ReadonlyMap<number, number>;
    readonly right: ReadonlyMap<number, number>;
    readonly advance: number;
    readonly bandsPerEm: number;
}> {
    static readonly traceOutline = (font: Font, glyph: number): readonly (readonly Point[])[] => {
        const byFont = OUTLINES.getOrInsertComputed(font, () => new Map());
        const cached = byFont.get(glyph);
        if (cached !== undefined) {
            return cached;
        }
        TRACED.length = 0;
        font.drawGlyph(glyph, DRAW_FUNCS);
        const contours = TRACED.filter((contour) => contour.length >= 2);
        TRACED.length = 0;
        byFont.set(glyph, contours);
        return contours;
    };
    static readonly of = (shaped: ShapedText, face: Pick<Face, 'font' | 'unitsPerEm' | 'metrics'>, { bandsPerEm = face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const { unitsPerEm } = face;
        const slant = Math.tan((face.metrics.italicAngle * Math.PI) / 180);
        const [, placed] = Array.mapAccum(shaped.glyphs, ORIGIN, (pen, glyph) => [[pen[0] + glyph.xAdvance, pen[1] + glyph.yAdvance] as const, { glyph: glyph.glyph, pen, xOffset: glyph.xOffset, yOffset: glyph.yOffset, stretch: glyph.scale }]);
        const contours = placed.flatMap((entry) => Array.cartesian([entry], Profile.traceOutline(face.font, entry.glyph)));
        const segments = contours.flatMap(([entry, contour]) => Array.cartesian([entry], Array.window(contour, 2)));
        const hits = segments.flatMap(([{ pen, xOffset, yOffset, stretch }, [from, to]]) => {
            const x0 = ((from[0] * stretch + from[1] * slant) / unitsPerEm + pen[0] + xOffset) * scale;
            const y0 = (from[1] / unitsPerEm + pen[1] + yOffset) * scale * bandsPerEm;
            const x1 = ((to[0] * stretch + to[1] * slant) / unitsPerEm + pen[0] + xOffset) * scale;
            const y1 = (to[1] / unitsPerEm + pen[1] + yOffset) * scale * bandsPerEm;
            return crossings([x0, y0], [x1, y1]);
        });
        const reduced = Map.groupBy(hits, Struct.get('band'))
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
        if (!Array.isArrayNonEmpty(touching)) {
            return this;
        }
        const offset = sign * Array.min(touching, Order.Number);
        const moved = new Map([...edge, ...line.map(([band, x]) => [band, offset + x] as const)]);
        return new Profile({ ...this, [side]: moved });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const asPoint = ([x = 0, y = 0]: readonly number[]): Point => [x, y];
const appendCurve = (contour: Point[] | undefined, ...controls: readonly Point[]) => {
    const cursor = contour?.at(-1);
    if (contour === undefined || cursor === undefined || controls.every(([x, y]) => x === cursor[0] && y === cursor[1])) {
        return;
    }
    const curve = [[cursor[0], cursor[1]], ...controls.map(([x, y]) => [x, y])];
    contour.push(
        ...splitByDeviationFromStraightLine(curve, TOLERANCE)
            .slice(1)
            .map(flow(evaluate(curve), asPoint)),
    );
};
const crossing = (band: number, entry: number, exit: number) => ({ band, left: Math.min(entry, exit), right: Math.max(entry, exit) });
const crossings = (from: Point, to: Point) => {
    const [low, high] = [Math.min(from[1], to[1]), Math.max(from[1], to[1])];
    if (low === high) {
        return [crossing(Math.floor(low), from[0], to[0])];
    }
    const [first, last] = [Math.floor(low), Math.ceil(high) - 1];
    const at = (y: number) => from[0] + ((to[0] - from[0]) * (y - from[1])) / (to[1] - from[1]);
    return first <= last ? Array.range(first, last).map((band) => crossing(band, at(Math.max(low, band)), at(Math.min(high, band + 1)))) : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const DRAW_FUNCS = new DrawFuncs();
DRAW_FUNCS.setMoveToFunc((x, y) => {
    TRACED.push([[x, y]]);
});
DRAW_FUNCS.setLineToFunc((x, y) => {
    const contour = TRACED.at(-1);
    const cursor = contour?.at(-1);
    if (contour !== undefined && (cursor === undefined || cursor[0] !== x || cursor[1] !== y)) {
        contour.push([x, y]);
    }
});
DRAW_FUNCS.setQuadraticToFunc((cx, cy, x, y) => {
    appendCurve(TRACED.at(-1), [cx, cy], [x, y]);
});
DRAW_FUNCS.setCubicToFunc((c1x, c1y, c2x, c2y, x, y) => {
    appendCurve(TRACED.at(-1), [c1x, c1y], [c2x, c2y], [x, y]);
});
DRAW_FUNCS.setClosePathFunc(() => {
    const contour = TRACED.at(-1);
    const start = contour?.at(0);
    const cursor = contour?.at(-1);
    if (contour !== undefined && start !== undefined && cursor !== undefined && (cursor[0] !== start[0] || cursor[1] !== start[1])) {
        contour.push(start);
    }
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Profile };
