import { Buffer } from 'node:buffer';
import { readSfntOtf, writeSfntOtf } from '@ot-builder/io-bin-sfnt';
import { Array, Match, Predicate, Record } from 'effect';
import { type ColorLayer, Font, Glyph, type PaletteColor, Path } from 'opentype.js';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodedValue = Match.type<number | string | Uint8Array>().pipe(
    Match.when(Predicate.isNumber, (word) => Buffer.of(word >> 8, word)),
    Match.when(Predicate.isString, (text) => Buffer.from(text)),
    Match.orElse((bytes) => bytes),
);

const encodeRow = (row: readonly (number | string | Uint8Array)[]) => Buffer.concat(row.map(encodedValue));

const encodeNames = (names: Readonly<Record<number, string>>) => {
    const strings = Record.toEntries(names).map(([id, text]) => [globalThis.Number(id), Buffer.from(text, 'utf16le').swap16()] as const);
    const [, records] = Array.mapAccum(strings, 0, (offset, [id, text]) => [offset + text.byteLength, [3, 1, 0x04_09, id, text.byteLength, offset]] as const);
    return [0, strings.length, 6 + strings.length * 12, ...records.flat(), ...strings.map(([, text]) => text)];
};

// --- [FIXTURES] ------------------------------------------------------------------------

const drawFont = ({
    family = 'Sample',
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
}): ReturnType<typeof readSfntOtf> => {
    const font = new Font({
        familyName: family,
        styleName: 'Regular',
        unitsPerEm: 1000,
        ascender: 800,
        descender: -200,
        glyphs: [{ name: '.notdef', unicode: 0, advance: 500, right: 400, top: 600 }, ...glyphs].map(
            ({ name, unicode, advance, left = 0, bottom = 0, right, top }) =>
                new Glyph({ name, unicode, advanceWidth: advance, path: Object.assign(new Path(), { commands: [{ type: 'M', x: left, y: bottom }, { type: 'L', x: right, y: bottom }, { type: 'L', x: right, y: top }, { type: 'L', x: left, y: top }, { type: 'Z' }] satisfies Path['commands'] }) }),
        ),
    });
    palettes.forEach((palette) => font.palettes.add(palette));
    layers.forEach((paint, glyph) => font.layers.add(glyph, paint));
    const sfnt = readSfntOtf(Buffer.from(font.toArrayBuffer()));
    sfnt.tables.get('head')?.fill(0, 20, 36);
    return sfnt;
};

const sampleFont = ({ names, tables = {}, ...outlines }: ({ readonly source: Uint8Array } | Parameters<typeof drawFont>[0]) & { readonly names?: Parameters<typeof encodeNames>[0]; readonly tables?: Readonly<Record<string, Parameters<typeof encodeRow>[0]>> } = {}): Uint8Array => {
    const font = 'source' in outlines ? readSfntOtf(Buffer.from(outlines.source)) : drawFont(outlines);
    font.tables.get('head')?.fill(0, 8, 12);
    Record.toEntries(names === undefined ? tables : { name: encodeNames(names), ...tables }).forEach(([tag, row]) => {
        font.tables.set(tag, encodeRow(row));
    });
    return Uint8Array.from(writeSfntOtf(font));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { sampleFont };
