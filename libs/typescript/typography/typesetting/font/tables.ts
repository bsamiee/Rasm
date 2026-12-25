import { Blob } from '@rasm/harfbuzz/blob';
import { Face } from '@rasm/harfbuzz/face';
import { type Decoder, Endian, fixDecoderSize, getArrayDecoder, getI16Decoder, getI32Decoder, getStructDecoder, getTupleDecoder, getU16Decoder, getU32Decoder, getUtf8Decoder, transformDecoder } from '@solana/codecs';
import { Array, Effect, Number, Option, Record, String, Struct } from 'effect';
import { TypesettingError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const BIG = { endian: Endian.Big } as const;
const uint16 = getU16Decoder(BIG);
const int16 = getI16Decoder(BIG);
const fixed = transformDecoder(getI32Decoder(BIG), (value) => value / 2 ** 16);
const word = { size: uint16.fixedSize } as const;
const STAT = getStructDecoder([
    ['major', uint16],
    ['minor', uint16],
    ['axisSize', uint16],
    ['axisCount', uint16],
    ['axes', getU32Decoder(BIG)],
    ['valueCount', uint16],
    ['values', getU32Decoder(BIG)],
]);
const AXIS = getStructDecoder([
    ['tag', fixDecoderSize(getUtf8Decoder(), 4)],
    ['nameId', uint16],
    ['ordering', uint16],
]);
const AXIS_VALUE = getStructDecoder([
    ['format', uint16],
    ['index', uint16],
    ['flags', uint16],
    ['nameId', uint16],
]);
const NAME = getStructDecoder([
    ['platformId', uint16],
    ['encodingId', uint16],
    ['languageId', uint16],
    ['nameId', uint16],
    ['length', uint16],
    ['start', uint16],
]);
const SEGMENT = getStructDecoder([
    ['last', uint16],
    ['first', uint16],
    ['value', uint16],
]);
const BOUNDS = getStructDecoder([
    ['minX', int16],
    ['minY', int16],
    ['maxX', int16],
    ['maxY', int16],
]);
const EDGES = getStructDecoder([
    ['left', int16],
    ['top', int16],
    ['right', int16],
    ['bottom', int16],
]);
const USAGE = { editable: 0x00_08, preview: 0x00_04, restricted: 0x00_02 } as const;
const OUTLINES = ['glyf', 'CFF ', 'CFF2'] as const;
const UTF8 = new TextDecoder();

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeEach = <A>(count: number, start: number, stride: number, decode: (offset: number) => A): readonly A[] => globalThis.Array.from({ length: count }, (_, index) => decode(start + index * stride));
const point = (value: number, linked = Option.none<number>()) => ({ min: value, nominal: value, max: value, linked });
const AXIS_LOCATIONS = new Map<number, (bytes: Uint8Array, offset: number, index: number) => readonly (readonly [axis: number, location: ReturnType<typeof point>])[]>([
    [1, (bytes, offset, axis) => [[axis, point(fixed.decode(bytes, offset))]]],
    [
        2,
        (bytes, offset, axis) => {
            const [nominal, min, max] = getTupleDecoder([fixed, fixed, fixed]).decode(bytes, offset);
            return [[axis, { ...point(nominal), min, max }]];
        },
    ],
    [3, (bytes, offset, axis) => [[axis, point(fixed.decode(bytes, offset), Option.some(fixed.decode(bytes, offset + fixed.fixedSize)))]]],
    [
        4,
        (bytes, offset, size) =>
            getArrayDecoder(getTupleDecoder([uint16, fixed]), { size })
                .decode(bytes, offset)
                .map(([axis, value]) => [axis, point(value)]),
    ],
]);
const LOOKUPS = new Map<number, (bytes: Uint8Array, offset: number, glyphs: number) => readonly (readonly [glyph: number, value: number])[]>([
    [0, (bytes, offset, glyphs) => run(bytes, { start: offset, first: 0, count: glyphs, stride: word.size })],
    [2, (bytes, offset) => segments(bytes, offset, SEGMENT).flatMap(({ first, last, value }) => decodeEach(last - first + 1, first, 1, (glyph) => [glyph, value] as const))],
    [4, (bytes, offset) => segments(bytes, offset, SEGMENT).flatMap(({ first, last, value }) => run(bytes, { start: offset - word.size + value, first, count: last - first + 1, stride: word.size }))],
    [6, (bytes, offset) => segments(bytes, offset, getTupleDecoder([uint16, uint16])).map(([glyph, value]) => [glyph, value] as const)],
    [
        8,
        (bytes, offset) => {
            const [first, count] = getTupleDecoder([uint16, uint16]).decode(bytes, offset);
            return run(bytes, { start: offset + 2 * word.size, first, count, stride: word.size });
        },
    ],
    [
        10,
        (bytes, offset) => {
            const [stride, first, count] = getTupleDecoder([uint16, uint16, uint16]).decode(bytes, offset);
            return run(bytes, { start: offset + 3 * word.size, first, count, stride });
        },
    ],
]);
const run = (bytes: Uint8Array, { start, first, count, stride }: { readonly start: number; readonly first: number; readonly count: number; readonly stride: number }) => decodeEach(count, start, stride, (offset) => uint16.decode(bytes, offset)).map((value, index) => [first + index, value] as const);
const segments = <A>(bytes: Uint8Array, offset: number, unit: Decoder<A>): readonly A[] => {
    const [stride, count] = getTupleDecoder([uint16, uint16]).decode(bytes, offset);
    return decodeEach(count, offset + 5 * word.size, stride, (position) => unit.decode(bytes, position));
};
const distances = (bytes: Uint8Array, glyphs: number) => {
    const [version, format, lookup] = getTupleDecoder([fixed, uint16, uint16]).decode(bytes);
    return (version === 1 && format === 0 ? (LOOKUPS.get(lookup)?.(bytes, 8, glyphs) ?? []) : []).filter(([glyph, offset]) => glyph < glyphs && offset !== 0);
};
const table =
    (handle: Face, subject: string) =>
    <A>(tag: string, decode: (bytes: Uint8Array, glyphs: number) => A) =>
        Option.fromUndefinedOr(handle.referenceTable(tag)).pipe(
            Option.map((bytes) => Effect.try({ try: () => decode(bytes, handle.glyphCount()), catch: TypesettingError.from({ _tag: 'Unreadable' }, `${tag} table of ${subject}`) })),
            Effect.transposeOption,
        );

const FontTables = {
    members: (data: Uint8Array, subject: string) => {
        const blob = new Blob(data);
        const members = decodeEach(Face.count(blob), 0, 1, (index) => new Face(blob, index));
        return Effect.fromOption(Option.liftPredicate(members, Array.isReadonlyArrayNonEmpty), () => TypesettingError.of({ _tag: 'Unreadable' }, subject));
    },
    names: (handle: Face, subject: string) =>
        table(handle, subject)('name', (bytes) => {
            const [, count, storage] = getTupleDecoder([uint16, uint16, uint16]).decode(bytes);
            return decodeEach(count, 3 * word.size, NAME.fixedSize, (offset) => NAME.decode(bytes, offset))
                .filter(({ start, length }) => storage + start + length <= bytes.byteLength)
                .map(({ start, length, ...record }) => ({ ...record, data: bytes.subarray(storage + start, storage + start + length) }));
        }),
    read: (handle: Face, subject: string) => {
        const readTable = table(handle, subject);
        const required = Effect.fromOption(() => TypesettingError.of({ _tag: 'Unreadable' }, `required table of ${subject}`));
        return Effect.all({
            embedding: readTable('OS/2', (bytes) => {
                const fsType = uint16.decode(bytes, 8);
                const permission = Option.match(
                    Record.findFirst(USAGE, (bit) => (fsType & bit) !== 0),
                    { onNone: () => 'installable' as const, onSome: ([usage]) => usage },
                );
                return { permission, subsetting: (fsType & 0x01_00) === 0, outlines: (fsType & 0x02_00) === 0 };
            }),
            typo: Effect.map(
                readTable('OS/2', (bytes) => (bytes.byteLength < 72 ? Option.none() : Option.some({ ascender: int16.decode(bytes, 68), descender: int16.decode(bytes, 70) }))),
                Option.flatten,
            ),
            monospace: Effect.flatMap(
                readTable('post', (bytes) => getU32Decoder(BIG).decode(bytes, 12) !== 0),
                required,
            ),
            bounds: Effect.flatMap(
                readTable('head', (bytes) => BOUNDS.decode(bytes, 36)),
                required,
            ),
            styles: readTable('STAT', (bytes) => {
                const { minor, axisSize, axisCount, axes, valueCount, values } = STAT.decode(bytes);
                const design = decodeEach(axisCount, axes, axisSize, (offset) => AXIS.decode(bytes, offset));
                return {
                    fallbackId: minor < 1 ? Option.none() : Option.some(uint16.decode(bytes, STAT.fixedSize)),
                    values: decodeEach(valueCount, values, word.size, (offset) => values + uint16.decode(bytes, offset)).flatMap((offset) => {
                        const { format, index, flags, nameId } = AXIS_VALUE.decode(bytes, offset);
                        const located = (AXIS_LOCATIONS.get(format)?.(bytes, offset + AXIS_VALUE.fixedSize, index) ?? []).map(([axis, location]) => ({ ...Array.getUnsafe(design, axis), location }));
                        return Array.isReadonlyArrayNonEmpty(located) ? [{ axes: Record.fromIterableWith(located, ({ tag, location }) => [tag, location]), nameId, ordering: Number.ReducerMin.combineAll(located.map(Struct.get('ordering'))), elidable: (flags & 0x02) !== 0, olderSibling: (flags & 0x01) !== 0 }] : [];
                    }),
                };
            }),
            opticalBounds: Effect.map(
                readTable('opbd', (bytes, glyphs) => distances(bytes, glyphs).map(([glyph, offset]) => ({ glyph, ...EDGES.decode(bytes, offset) }))),
                Option.match({ onNone: () => ({ left: new Map<number, number>(), right: new Map<number, number>() }), onSome: (rows) => ({ left: new Map(rows.map(({ glyph, left }) => [glyph, left])), right: new Map(rows.map(({ glyph, right }) => [glyph, 0 - right])) }) }),
            ),
            ligatureCarets: Effect.map(
                readTable('lcar', (bytes, glyphs) => new Map(distances(bytes, glyphs).map(([glyph, offset]) => [glyph, getArrayDecoder(int16, { size: uint16 }).decode(bytes, offset)] as const))),
                Option.getOrElse(() => new Map<number, readonly number[]>()),
            ),
        });
    },
    outlines: (handle: Face) => {
        const tags = new Set(handle.tableTags());
        return Array.findFirst(OUTLINES, (tag) => tags.has(tag));
    },
    languages: (handle: Face) =>
        Record.map({ design: 'dlng', supported: 'slng' }, (tag) =>
            UTF8.decode(handle.meta(tag))
                .split(',')
                .map((language) => language.trim())
                .filter(String.isNonEmpty),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontTables };
