import { Array, Number, Order, Struct } from 'effect';
import { tagFromString, tagToString } from 'harfbuzzjs/constants';
import { Font, Glyph, Path } from 'opentype.js';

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

const rectPath = ({ left = 0, bottom = 0, right, top }: Pick<GlyphSpec, 'left' | 'bottom' | 'right' | 'top'>): Path => {
    const path = new Path();
    path.moveTo(left, bottom);
    path.lineTo(right, bottom);
    path.lineTo(right, top);
    path.lineTo(left, top);
    path.close();
    return path;
};

const withTables = (sfnt: Uint8Array, additions: ReadonlyMap<string, Uint8Array>): Uint8Array => {
    const view = new DataView(sfnt.buffer, sfnt.byteOffset, sfnt.byteLength);
    const existing = new Map(
        Array.makeBy(view.getUint16(4), (index) => {
            const at = 12 + index * 16;
            const offset = view.getUint32(at + 8);
            const length = view.getUint32(at + 12);
            return [tagToString(view.getUint32(at)), sfnt.slice(offset, offset + length)] as const;
        }),
    );
    const merged = Array.sortWith([...new Map([...existing, ...additions]).entries()], ([tag]) => tagFromString(tag) >>> 0, Order.Number);
    const numTables = merged.length;
    const entrySelector = Math.floor(Math.log2(numTables));
    const searchRange = 2 ** entrySelector * 16;
    const [, records] = Array.mapAccum(merged, 12 + numTables * 16, (offset, [tag, data]) => {
        const rem = data.byteLength & 3;
        const padded = rem === 0 ? data : concat([data, new Uint8Array(4 - rem)]);
        const paddedView = new DataView(padded.buffer, padded.byteOffset, padded.byteLength);
        const checksum = Array.reduce(
            Array.makeBy(padded.byteLength / 4, (index) => paddedView.getUint32(index * 4)),
            0,
            (sum, word) => (sum + word) >>> 0,
        );
        return [offset + padded.byteLength, { tag, data, padded, offset, checksum }] as const;
    });
    return concat([u32(view.getUint32(0)), u16(numTables), u16(searchRange), u16(entrySelector), u16(numTables * 16 - searchRange), ...records.flatMap(({ tag, checksum, offset, data }) => [u32(tagFromString(tag)), u32(checksum), u32(offset), u32(data.byteLength)]), ...records.map(Struct.get('padded'))]);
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
    build: ({ family = 'SyntheticProbe', glyphs, color = false, tables = new Map() }: { readonly family?: string; readonly glyphs: readonly GlyphSpec[]; readonly color?: boolean; readonly tables?: ReadonlyMap<string, Uint8Array> }): Uint8Array => {
        const font = new Font({
            familyName: family,
            styleName: 'Regular',
            unitsPerEm: 1000,
            ascender: 800,
            descender: -200,
            createdTimestamp: 1_700_000_000,
            glyphs: [new Glyph({ name: '.notdef', unicode: 0, advanceWidth: 500, path: rectPath({ right: 400, top: 600 }) }), ...glyphs.map((spec) => new Glyph({ name: spec.name, unicode: spec.unicode, advanceWidth: spec.advance, path: rectPath(spec) }))],
        });
        const base = new Uint8Array(font.toArrayBuffer());
        const extra = color
            ? new Map([...tables, ['CPAL', concat([u16(0), u16(2), u16(2), u16(4), u32(16), u16(0), u16(2), Uint8Array.of(0, 0, 255, 255, 255, 0, 0, 255, 0, 255, 0, 255, 0, 255, 255, 255)])], ['COLR', concat([u16(0), u16(1), u32(14), u32(20), u16(2), u16(1), u16(0), u16(2), u16(1), u16(0), u16(2), u16(1)])]])
            : tables;
        return extra.size === 0 ? base : withTables(base, extra);
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { SyntheticFont };
