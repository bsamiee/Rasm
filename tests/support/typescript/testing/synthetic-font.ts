import { Buffer } from 'node:buffer';
import { Array, Match, Order, Predicate, Record } from 'effect';
import { type ColorLayer, Font, Glyph, type PaletteColor, Path } from 'opentype.js';

// --- [OPERATIONS] ----------------------------------------------------------------------

const long = (value: number) => [value >>> 16, value] as const;

const encodedValue = Match.type<number | string | Uint8Array>().pipe(
    Match.when(Predicate.isNumber, (word) => Buffer.of(word >> 8, word)),
    Match.when(Predicate.isString, (text) => Buffer.from(text)),
    Match.orElse((bytes) => bytes),
);

const encoded = (row: readonly (number | string | Uint8Array)[]) => Buffer.concat(row.map(encodedValue));

const drawn = ({
    family = 'SyntheticProbe',
    glyphs = [
        { name: 'A', unicode: 0x41, advance: 600, right: 500, top: 700 },
        { name: 'B', unicode: 0x42, advance: 600, right: 500, top: 700 },
        { name: 'eacute', unicode: 0xe9, advance: 550, right: 450, top: 500 },
    ],
    palettes = [],
    layers = new Map(),
}: {
    readonly family?: string;
    readonly glyphs?: readonly { readonly name: string; readonly unicode: number; readonly advance: number; readonly left?: number; readonly bottom?: number; readonly right: number; readonly top: number }[];
    readonly palettes?: readonly (readonly PaletteColor[])[];
    readonly layers?: ReadonlyMap<number, readonly ColorLayer[]>;
}) => {
    const font = new Font({
        familyName: family,
        styleName: 'Regular',
        unitsPerEm: 1000,
        ascender: 800,
        descender: -200,
        createdTimestamp: 1_700_000_000,
        glyphs: [{ name: '.notdef', unicode: 0, advance: 500, right: 400, top: 600 }, ...glyphs].map(
            ({ name, unicode, advance, left = 0, bottom = 0, right, top }) =>
                new Glyph({ name, unicode, advanceWidth: advance, path: Object.assign(new Path(), { commands: [{ type: 'M', x: left, y: bottom }, { type: 'L', x: right, y: bottom }, { type: 'L', x: right, y: top }, { type: 'L', x: left, y: top }, { type: 'Z' }] satisfies Path['commands'] }) }),
        ),
    });
    palettes.forEach((palette) => font.palettes.add(palette));
    layers.forEach((paint, glyph) => font.layers.add(glyph, paint));
    return font.toArrayBuffer();
};

const named = (names: Readonly<Record<number, string>>) => {
    const strings = Record.toEntries(names).map(([id, text]) => [globalThis.Number(id), Buffer.from(text, 'utf16le').swap16()] as const);
    const [, records] = Array.mapAccum(strings, 0, (offset, [id, text]) => [offset + text.byteLength, [3, 1, 0x04_09, id, text.byteLength, offset]] as const);
    return [0, strings.length, 6 + strings.length * 12, ...records.flat(), ...strings.map(([, text]) => text)];
};

const syntheticFont = (outlines: Uint8Array | Parameters<typeof drawn>[0] = {}, { names, tables = {} }: { readonly names?: Parameters<typeof named>[0]; readonly tables?: Readonly<Record<string, Parameters<typeof encoded>[0]>> } = {}): Uint8Array => {
    const source = Buffer.from(outlines instanceof Uint8Array ? outlines : new Uint8Array(drawn(outlines)));
    const held = Array.makeBy(source.readUInt16BE(4), (index) => {
        const at = 12 + index * 16;
        const offset = source.readUInt32BE(at + 8);
        const tag = source.toString('latin1', at, at + 4);
        const data = source.subarray(offset, offset + source.readUInt32BE(at + 12));
        return [tag, tag === 'head' && !(outlines instanceof Uint8Array) ? Buffer.concat([data.subarray(0, 28), data.subarray(20, 28), data.subarray(36)]) : data] as const;
    });
    const placed = Array.sortWith(Record.toEntries({ ...Record.fromEntries(held), ...Record.map(names === undefined ? tables : { name: named(names), ...tables }, encoded) }), ([tag]) => tag, Order.String).map(([tag, data]) => ({
        tag,
        size: data.byteLength,
        data: Buffer.concat([data], Math.ceil(data.byteLength / 4) * 4),
    }));
    const [, directory] = Array.mapAccum(placed, 12 + placed.length * 16, (offset, { tag, size, data }) => [offset + data.byteLength, [tag, 0, 0, ...long(offset), ...long(size)]] as const);
    const selector = Math.floor(Math.log2(placed.length));
    const range = 2 ** selector * 16;
    return Uint8Array.from(Buffer.concat([source.subarray(0, 4), encoded([placed.length, range, selector, placed.length * 16 - range, ...directory.flat()]), ...placed.map(({ data }) => data)]));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { syntheticFont };
