import { Array, Iterable, Number, Order, Struct, UndefinedOr } from 'effect';
import { tagFromString, tagToString } from 'harfbuzzjs/constants';
import { type ColorLayer, Font, Glyph, type PaletteColor, Path } from 'opentype.js';

// --- [TYPES] ---------------------------------------------------------------------------

type GlyphSpec = { readonly name: string; readonly unicode: number; readonly advance: number; readonly left?: number; readonly bottom?: number; readonly right: number; readonly top: number };

// --- [OPERATIONS] ----------------------------------------------------------------------

const u16 = (value: number) => Uint8Array.of((value >>> 8) & 0xff, value & 0xff);

const u32 = (value: number) => Uint8Array.of((value >>> 24) & 0xff, (value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff);

const concat = (parts: readonly Uint8Array[]): Uint8Array => {
    const out = new Uint8Array(Number.sumAll(parts.map(Struct.get('byteLength'))));
    Array.reduce(parts, 0, (offset, part) => {
        out.set(part, offset);
        return offset + part.byteLength;
    });
    return out;
};

const rectPath = ({ left = 0, bottom = 0, right, top }: Pick<GlyphSpec, 'left' | 'bottom' | 'right' | 'top'>): Path =>
    Object.assign(new Path(), { commands: [{ type: 'M', x: left, y: bottom }, { type: 'L', x: right, y: bottom }, { type: 'L', x: right, y: top }, { type: 'L', x: left, y: top }, { type: 'Z' }] satisfies Path['commands'] });

const checksum = (view: DataView) =>
    Iterator.from(Iterable.makeBy((index) => view.getUint32(index * 4)))
        .take(view.byteLength / 4)
        .reduce((sum, word) => (sum + word) >>> 0, 0);

const withTables = (sfnt: Uint8Array, additions: ReadonlyMap<string, Uint8Array>): Uint8Array => {
    const view = new DataView(sfnt.buffer, sfnt.byteOffset, sfnt.byteLength);
    const existing = Array.makeBy(view.getUint16(4), (index) => {
        const at = 12 + index * 16;
        const offset = view.getUint32(at + 8);
        return [tagToString(view.getUint32(at)), sfnt.subarray(offset, offset + view.getUint32(at + 12))] as const;
    });
    const merged = Array.sortWith([...new Map([...existing, ...additions])], ([tag]) => tagFromString(tag) >>> 0, Order.Number);
    const numTables = merged.length;
    const entrySelector = Math.floor(Math.log2(numTables));
    const searchRange = 2 ** entrySelector * 16;
    const [size, records] = Array.mapAccum(merged, 12 + numTables * 16, (offset, [tag, data]) => {
        const paddedSize = Math.ceil(data.byteLength / 4) * 4;
        return [offset + paddedSize, { tag, data, offset, paddedSize }] as const;
    });
    const bytes = new Uint8Array(size);
    const out = new DataView(bytes.buffer);
    out.setUint32(0, view.getUint32(0));
    out.setUint16(4, numTables);
    out.setUint16(6, searchRange);
    out.setUint16(8, entrySelector);
    out.setUint16(10, numTables * 16 - searchRange);
    records.forEach(({ tag, data, offset, paddedSize }, index) => {
        bytes.set(data, offset);
        const table = new DataView(bytes.buffer, offset, paddedSize);
        const at = 12 + index * 16;
        UndefinedOr.map(tag === 'head' ? table : undefined, (header) => header.setUint32(8, 0));
        out.setUint32(at, tagFromString(tag));
        out.setUint32(at + 4, checksum(table));
        out.setUint32(at + 8, offset);
        out.setUint32(at + 12, data.byteLength);
    });
    const head = records.find(({ tag }) => tag === 'head');
    UndefinedOr.map(head, ({ offset }) => out.setUint32(offset + 8, 0xb1_b0_af_ba - checksum(out)));
    return bytes;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const SyntheticFont = {
    u16,
    i16: (value: number) => u16(value & 0xff_ff),
    u32,
    fixed: (value: number) => u32(Math.round(value * 0x1_00_00) >>> 0),
    concat,
    utf16Be: (text: string): Uint8Array => concat(Array.makeBy(text.length, (index) => u16(text.charCodeAt(index)))),
    nameTable: (records: readonly { readonly platformId: number; readonly encodingId: number; readonly languageId: number; readonly nameId: number; readonly data: Uint8Array }[]): Uint8Array => {
        const sorted = Array.sortWith(records, ({ platformId, encodingId, languageId, nameId }) => [platformId, encodingId, languageId, nameId] as const, Order.Tuple([Order.Number, Order.Number, Order.Number, Order.Number]));
        const [, placed] = Array.mapAccum(sorted, 0, (offset, record) => [offset + record.data.byteLength, { ...record, offset }] as const);
        return concat([u16(0), u16(placed.length), u16(6 + placed.length * 12), ...placed.flatMap(({ platformId, encodingId, languageId, nameId, data, offset }) => [u16(platformId), u16(encodingId), u16(languageId), u16(nameId), u16(data.byteLength), u16(offset)]), ...placed.map(Struct.get('data'))]);
    },
    withTables,
    build: ({
        family = 'SyntheticProbe',
        glyphs,
        palettes,
        layers,
        tables,
    }: {
        readonly family?: string;
        readonly glyphs: readonly GlyphSpec[];
        readonly palettes?: readonly (readonly PaletteColor[])[];
        readonly layers?: ReadonlyMap<number, readonly ColorLayer[]>;
        readonly tables?: ReadonlyMap<string, Uint8Array>;
    }): Uint8Array => {
        const font = new Font({
            familyName: family,
            styleName: 'Regular',
            unitsPerEm: 1000,
            ascender: 800,
            descender: -200,
            createdTimestamp: 1_700_000_000,
            glyphs: [new Glyph({ name: '.notdef', unicode: 0, advanceWidth: 500, path: rectPath({ right: 400, top: 600 }) }), ...glyphs.map((spec) => new Glyph({ name: spec.name, unicode: spec.unicode, advanceWidth: spec.advance, path: rectPath(spec) }))],
        });
        palettes?.forEach((palette) => font.palettes.add(palette));
        layers?.forEach((paint, glyph) => font.layers.add(glyph, paint));
        const base = new Uint8Array(font.toArrayBuffer());
        return tables === undefined || tables.size === 0 ? base : withTables(base, tables);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SyntheticFont };
