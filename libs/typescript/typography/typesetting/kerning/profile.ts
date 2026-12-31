import { StyleTag } from '@rasm/harfbuzz/types';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Cache, Data, Duration, Effect, Exit, Function, Number, Record, Result, Struct } from 'effect';
import type { FontInstance } from '#/font/instance';
import type { CharacterStyle } from '#/style/character';
import type { ShapedText } from '#/text/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

type Side = 'left' | 'right';
type Subject = Pick<FontInstance, 'character' | 'synthesis'> & { readonly script: string };

class KerningProfile extends Data.Class<{ readonly left: ReadonlyMap<number, number>; readonly right: ReadonlyMap<number, number>; readonly advance: number; readonly bandsPerEm: number }> {
    static readonly of = (shaped: ShapedText, { bandsPerEm = shaped.font.face.unitsPerEm, scale = 1 }: { readonly bandsPerEm?: number; readonly scale?: number } = {}) => {
        const bandsPerUnit = (scale * bandsPerEm) / shaped.size;
        const inked = Map.groupBy(
            shaped.drawing
                .outline()
                .transform(Transform.make({ a: bandsPerUnit, b: 0, c: -shaped.font.font.style(StyleTag.SLANT_RATIO) * bandsPerUnit, d: bandsPerUnit, e: 0, f: 1 / 2 }))
                .flatten(1)
                .toPolygons()
                .filter(Array.isArrayNonEmpty)
                .flatMap((ring) => Array.window([...ring, Array.headNonEmpty(ring)], 2))
                .filter(([from, to]) => from.y !== to.y)
                .flatMap(([from, to]) => {
                    const low = Math.min(from.y, to.y);
                    const high = Math.max(from.y, to.y);
                    const xAt = (y: number) => (from.x + ((to.x - from.x) * (y - from.y)) / (to.y - from.y)) / bandsPerEm;
                    return Array.range(Math.floor(low), Math.ceil(high) - 1).map((band) => {
                        const entry = xAt(Math.max(low, band));
                        const exit = xAt(Math.min(high, band + 1));
                        return { band, left: Math.min(entry, exit), right: Math.max(entry, exit) };
                    });
                }),
            Struct.get('band'),
        );
        return new KerningProfile({ ...Record.map(SIDES, ({ extreme }, side) => new Map(inked.entries().map(([band, crossings]) => [band, extreme.combineAll(crossings.values().map(Struct.get(side)))] as const))), advance: (shaped.advance() / shaped.size) * scale, bandsPerEm });
    };

    static readonly analyze = <A, E>(measure: (font: FontInstance, script: string) => Effect.Effect<A, E>) => {
        const faces = new WeakMap<FontInstance['face'], Cache.Cache<Subject, A, E>>();
        return Effect.fnUntraced(function* ({ face, character, synthesis, script }: Subject & Pick<FontInstance, 'face'> & Extract<CharacterStyle['kerning'], { readonly _tag: 'Optical' }>) {
            const cache = faces.get(face) ?? faces.getOrInsert(face, yield* Cache.makeWith((key: Subject) => measure(face.at(key.character, key.synthesis), key.script), { capacity: Infinity, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) }));
            return yield* Cache.get(cache, { character, synthesis, script });
        });
    };

    static readonly minimumGap = (left: KerningProfile, right: KerningProfile, offset = 0) =>
        left.right.entries().reduce((minimum, [band, edge]) => {
            const facing = right.left.get(band + offset);
            return facing === undefined ? minimum : Math.min(minimum, left.advance + facing - edge);
        }, Infinity);

    bound(side: Side, { slant, top, bottom }: { readonly slant: number; readonly top: number; readonly bottom: number }) {
        const { extreme, inward } = SIDES[side];
        const low = bottom * this.bandsPerEm;
        const high = top * this.bandsPerEm;
        const first = Math.ceil(low);
        const last = Math.ceil(high) - 1;
        const line = first <= last ? Array.range(first, last).map((band) => [band, (inward * slant * (band - low)) / (high - low)] as const) : [];
        const edge = this[side];
        const touching = Array.filterMap(line, ([band, x]) => Result.map(Result.fromNullishOr(edge.get(band), Function.constVoid), (inked) => inked - x));
        return Array.match(touching, {
            onEmpty: () => this,
            onNonEmpty: (offsets) => {
                const shift = extreme.combineAll(offsets);
                return new KerningProfile({ ...this, [side]: new Map([...edge, ...line.map(([band, x]) => [band, shift + x] as const)]) });
            },
        });
    }
}

// --- [VALUES] --------------------------------------------------------------------------

const SIDES = { left: { extreme: Number.ReducerMin, inward: 1 }, right: { extreme: Number.ReducerMax, inward: -1 } } as const satisfies Record<Side, { readonly extreme: typeof Number.ReducerMin; readonly inward: number }>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { KerningProfile };
