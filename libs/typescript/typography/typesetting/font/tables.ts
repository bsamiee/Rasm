import { Array, Data, Effect, Number, Option, Order, Record, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';
import { Blob, Face } from 'harfbuzzjs';
import { tagToString } from 'harfbuzzjs/constants';
import { TypographyError } from '#/errors';
import { Names } from '#/font/names';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TYPES = {
    uint8: { size: 1, read: (view: DataView, at: number) => view.getUint8(at) },
    int16: { size: 2, read: (view: DataView, at: number) => view.getInt16(at) },
    uint16: { size: 2, read: (view: DataView, at: number) => view.getUint16(at) },
    uint32: { size: 4, read: (view: DataView, at: number) => view.getUint32(at) },
    fixed: { size: 4, read: (view: DataView, at: number) => view.getInt32(at) / 0x1_00_00 },
    tag: { size: 4, read: (view: DataView, at: number) => view.getUint32(at) },
    longDateTime: { size: 8, read: (view: DataView, at: number) => view.getInt32(at) * 2 ** 32 + view.getUint32(at + 4) },
} as const;
const RECORDS = {
    os2: {
        version: 'uint16',
        xAvgCharWidth: 'int16',
        usWeightClass: 'uint16',
        usWidthClass: 'uint16',
        fsType: 'uint16',
        ySubscriptXSize: 'int16',
        ySubscriptYSize: 'int16',
        ySubscriptXOffset: 'int16',
        ySubscriptYOffset: 'int16',
        ySuperscriptXSize: 'int16',
        ySuperscriptYSize: 'int16',
        ySuperscriptXOffset: 'int16',
        ySuperscriptYOffset: 'int16',
        yStrikeoutSize: 'int16',
        yStrikeoutPosition: 'int16',
        sFamilyClass: 'int16',
        bFamilyType: 'uint8',
        bSerifStyle: 'uint8',
        bWeight: 'uint8',
        bProportion: 'uint8',
        bContrast: 'uint8',
        bStrokeVariation: 'uint8',
        bArmStyle: 'uint8',
        bLetterform: 'uint8',
        bMidline: 'uint8',
        bXHeight: 'uint8',
        ulUnicodeRange1: 'uint32',
        ulUnicodeRange2: 'uint32',
        ulUnicodeRange3: 'uint32',
        ulUnicodeRange4: 'uint32',
        achVendID: 'tag',
        fsSelection: 'uint16',
        usFirstCharIndex: 'uint16',
        usLastCharIndex: 'uint16',
    },
    typo: { sTypoAscender: 'int16', sTypoDescender: 'int16' },
    post: { version: 'uint32', italicAngle: 'fixed', underlinePosition: 'int16', underlineThickness: 'int16', isFixedPitch: 'uint32' },
    head: {
        majorVersion: 'uint16',
        minorVersion: 'uint16',
        fontRevision: 'fixed',
        checksumAdjustment: 'uint32',
        magicNumber: 'uint32',
        flags: 'uint16',
        unitsPerEm: 'uint16',
        created: 'longDateTime',
        modified: 'longDateTime',
        xMin: 'int16',
        yMin: 'int16',
        xMax: 'int16',
        yMax: 'int16',
    },
    fvar: { majorVersion: 'uint16', minorVersion: 'uint16', axesArrayOffset: 'uint16', reserved: 'uint16', axisCount: 'uint16', axisSize: 'uint16', instanceCount: 'uint16', instanceSize: 'uint16' },
    instanceRecord: { subfamilyNameID: 'uint16', flags: 'uint16' },
    coordinate: { coordinate: 'fixed' },
    postScriptName: { postScriptNameID: 'uint16' },
    aat: { version: 'fixed', format: 'uint16' },
    lookup: { format: 'uint16' },
    binarySearch: { format: 'uint16', unitSize: 'uint16', nUnits: 'uint16', searchRange: 'uint16', entrySelector: 'uint16', rangeShift: 'uint16' },
    segment: { lastGlyph: 'uint16', firstGlyph: 'uint16', value: 'uint16' },
    single: { glyph: 'uint16', value: 'uint16' },
    trimmed: { format: 'uint16', firstGlyph: 'uint16', glyphCount: 'uint16' },
    extended: { format: 'uint16', unitSize: 'uint16', firstGlyph: 'uint16', glyphCount: 'uint16' },
    opticalBounds: { left: 'int16', top: 'int16', right: 'int16', bottom: 'int16' },
    ligatureCarets: { count: 'uint16' },
    stat: { majorVersion: 'uint16', minorVersion: 'uint16', designAxisSize: 'uint16', designAxisCount: 'uint16', designAxesOffset: 'uint32', axisValueCount: 'uint16', offsetToAxisValueOffsets: 'uint32' },
    elidedFallback: { elidedFallbackNameID: 'uint16' },
    axisRecord: { axisTag: 'tag', axisNameID: 'uint16', axisOrdering: 'uint16' },
    axisValue: { format: 'uint16', axisIndex: 'uint16', flags: 'uint16', valueNameID: 'uint16' },
    pointValue: { format: 'uint16', axisIndex: 'uint16', flags: 'uint16', valueNameID: 'uint16', value: 'fixed' },
    rangeValue: { format: 'uint16', axisIndex: 'uint16', flags: 'uint16', valueNameID: 'uint16', nominalValue: 'fixed', rangeMinValue: 'fixed', rangeMaxValue: 'fixed' },
    linkedValue: { format: 'uint16', axisIndex: 'uint16', flags: 'uint16', valueNameID: 'uint16', value: 'fixed', linkedValue: 'fixed' },
    combinedValue: { format: 'uint16', axisCount: 'uint16', flags: 'uint16', valueNameID: 'uint16' },
    axisValueRecord: { axisIndex: 'uint16', value: 'fixed' },
    name: { version: 'uint16', count: 'uint16', storageOffset: 'uint16' },
    nameRecord: { platformID: 'uint16', encodingID: 'uint16', languageID: 'uint16', nameID: 'uint16', length: 'uint16', stringOffset: 'uint16' },
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, keyof typeof TYPES>>;
const USAGE = { editable: 0x00_08, preview: 0x00_04, restricted: 0x00_02 } as const;
const [NO_SUBSETTING, BITMAP_ONLY, OLDER_SIBLING_FONT_ATTRIBUTE, ELIDABLE_AXIS_VALUE_NAME] = [0x01_00, 0x02_00, 0x00_01, 0x00_02] as const;
const FONT_SPECIFIC_NAMES = { minimum: 256, maximum: 32_767 } as const;
const INWARD = { left: 1, right: -1 } as const;
const LANGUAGES = { design: 'dlng', supported: 'slng' } as const;
const UTF8 = new TextDecoder();

// --- [MODELS] --------------------------------------------------------------------------

const Outlines = Schema.Literals(['glyf', 'CFF ', 'CFF2']);
class Embedding extends Schema.Opaque<Embedding>()(Schema.Struct({ permission: Schema.Literals(['installable', ...Record.keys(USAGE)]), subsetting: Schema.Boolean, outlines: Schema.Boolean })) {}
class Os2 extends Schema.Opaque<Os2>()(Schema.Struct({ embedding: Embedding, typo: Schema.OptionFromOptionalKey(Schema.Struct(Struct.Record(['ascender', 'descender'], Schema.Int))) })) {}
class Bounds extends Schema.Opaque<Bounds>()(Schema.Struct(Struct.Record(['minX', 'minY', 'maxX', 'maxY'], Schema.Finite))) {}
const Location = Schema.TaggedUnion({ Point: { value: Schema.Finite, linked: Schema.OptionFromOptionalKey(Schema.Finite) }, Range: Struct.Record(['min', 'nominal', 'max'], Schema.Finite) });
class AxisValue extends Schema.Opaque<AxisValue>()(Schema.Struct({ values: Schema.Record(Schema.String, Location), nameId: Schema.Int, ordering: Schema.Int, ...Struct.Record(['elidable', 'olderSibling'], Schema.Boolean) })) {}
class Stat extends Schema.Opaque<Stat>()(Schema.Struct({ values: Schema.Array(AxisValue), fallbackNameId: Schema.OptionFromOptionalKey(Schema.Int) })) {}
class Languages extends Schema.Opaque<Languages>()(Schema.Struct(Struct.Record(Record.keys(LANGUAGES), Schema.Array(Schema.String)))) {}
class NamedInstance extends Schema.Opaque<NamedInstance>()(Schema.Struct({ subfamilyNameId: Schema.Int, postscriptNameId: Schema.OptionFromOptionalKey(Schema.Int), coordinates: Schema.Array(Schema.Finite) })) {}
class Bytes extends Schema.Opaque<Bytes>()(Schema.Struct({ data: Schema.Uint8Array })) {}
class NameRecord extends Schema.Opaque<NameRecord>()(Schema.Struct({ ...Struct.Record(['platformId', 'encodingId', 'languageId', 'nameId'], Schema.Int), data: Schema.Uint8Array })) {}
const decodeTable = <To extends Schema.Constraint, From extends Schema.Constraint & { readonly Type: Bytes }>(to: To, expected: string, parse: (view: DataView, input: NoInfer<From['Type']>) => To['Encoded']) =>
    Schema.decodeTo<To, From>(to, {
        decode: SchemaGetter.transformEffect((input) => Effect.try({ try: () => parse(new DataView(input.data.buffer, input.data.byteOffset, input.data.byteLength), input), catch: () => new SchemaIssue.InvalidValue({ expected }) })),
        encode: SchemaGetter.forbiddenEncoding,
    });
const Os2Table = Bytes.pipe(
    decodeTable(Os2, 'OS/2 fsType inside the table', (view) => {
        const { fsType } = read(RECORDS.os2, view, 0);
        return {
            embedding: {
                permission: Option.match(
                    Record.findFirst(USAGE, (bit) => (fsType & bit) !== 0),
                    { onNone: () => 'installable' as const, onSome: ([permission]) => permission },
                ),
                subsetting: (fsType & NO_SUBSETTING) === 0,
                outlines: (fsType & BITMAP_ONLY) === 0,
            },
            ...Record.getSomes({
                typo: Option.map(
                    Option.liftPredicate(size(RECORDS.os2), (at) => at + size(RECORDS.typo) <= view.byteLength),
                    (at) => {
                        const { sTypoAscender, sTypoDescender } = read(RECORDS.typo, view, at);
                        return { ascender: sTypoAscender, descender: sTypoDescender };
                    },
                ),
            }),
        };
    }),
);
const PostTable = Bytes.pipe(decodeTable(Schema.Boolean, 'post isFixedPitch inside the table', (view) => read(RECORDS.post, view, 0).isFixedPitch !== 0));
const HeadTable = Bytes.pipe(decodeTable(Bounds, 'head bounds inside the table', (view) => Struct.renameKeys(Struct.pick(read(RECORDS.head, view, 0), ['xMin', 'yMin', 'xMax', 'yMax']), { xMin: 'minX', yMin: 'minY', xMax: 'maxX', yMax: 'maxY' })));
const FvarTable = Bytes.pipe(
    decodeTable(Schema.Array(NamedInstance), 'fvar instance records inside the table', (view) => {
        const { axesArrayOffset, axisCount, axisSize, instanceCount, instanceSize } = read(RECORDS.fvar, view, 0);
        const named = size(RECORDS.instanceRecord) + axisCount * size(RECORDS.coordinate) + size(RECORDS.postScriptName) <= instanceSize;
        return positions(instanceCount, axesArrayOffset + axisCount * axisSize, instanceSize).map((at) => {
            const coordinates = at + size(RECORDS.instanceRecord);
            const postscriptNameId = Option.liftPredicate(coordinates + axisCount * size(RECORDS.coordinate), () => named).pipe(
                Option.map((postscript) => read(RECORDS.postScriptName, view, postscript).postScriptNameID),
                Option.filter((id) => Names.ids.postscriptName.some((postscript) => postscript === id) || Number.between(id, FONT_SPECIFIC_NAMES)),
            );
            return {
                subfamilyNameId: read(RECORDS.instanceRecord, view, at).subfamilyNameID,
                ...postscriptNameId.pipe(
                    Option.map((id) => ({ postscriptNameId: id })),
                    Option.getOrUndefined,
                ),
                coordinates: positions(axisCount, coordinates, size(RECORDS.coordinate)).map((coordinate) => read(RECORDS.coordinate, view, coordinate).coordinate),
            };
        });
    }),
);
const Distances = Bytes.mapFields(Struct.assign({ glyphs: Schema.Int }));
const OpbdTable = Distances.pipe(
    decodeTable(Schema.Struct(Struct.Record(Record.keys(INWARD), Schema.ReadonlyMap(Schema.Int, Schema.Int))), 'opbd offsets inside the table', (view, { glyphs }) => {
        const bounds = distances(view, glyphs).map(([glyph, offset]) => [glyph, read(RECORDS.opticalBounds, view, offset)] as const);
        return Record.map(INWARD, (inward, side) => new Map(bounds.map(([glyph, sides]) => [glyph, inward * sides[side]] as const).filter(([, adjustment]) => adjustment !== 0)));
    }),
);
const LcarTable = Distances.pipe(
    decodeTable(
        Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.Int)),
        'lcar offsets inside the table',
        (view, { glyphs }) => new Map(distances(view, glyphs).map(([glyph, offset]) => [glyph, positions(read(RECORDS.ligatureCarets, view, offset).count, offset + size(RECORDS.ligatureCarets), TYPES.int16.size).map((at) => TYPES.int16.read(view, at))] as const)),
    ),
);
const StatTable = Bytes.pipe(
    decodeTable(Stat, 'STAT axis value offsets inside the table', (view) => {
        const header = read(RECORDS.stat, view, 0);
        const axes = positions(header.designAxisCount, header.designAxesOffset, header.designAxisSize).map((at) => read(RECORDS.axisRecord, view, at));
        return {
            values: positions(header.axisValueCount, header.offsetToAxisValueOffsets, TYPES.uint16.size).flatMap((at) => {
                const value = header.offsetToAxisValueOffsets + TYPES.uint16.read(view, at);
                const { format, flags, valueNameID } = read(RECORDS.axisValue, view, value);
                return Option.fromUndefinedOr(AXIS_VALUES.get(format)).pipe(
                    Option.map((located) => located(view, value).map(([axis, location]) => [Array.getUnsafe(axes, axis), location] as const)),
                    Option.filter(Array.isArrayNonEmpty),
                    Option.map((located) => ({
                        values: Record.fromEntries(located.map(([{ axisTag }, location]) => [tagToString(axisTag), location] as const)),
                        nameId: valueNameID,
                        ordering: Array.min(
                            Array.map(located, ([{ axisOrdering }]) => axisOrdering),
                            Order.Number,
                        ),
                        elidable: (flags & ELIDABLE_AXIS_VALUE_NAME) !== 0,
                        olderSibling: (flags & OLDER_SIBLING_FONT_ATTRIBUTE) !== 0,
                    })),
                    Option.toArray,
                );
            }),
            ...Record.getSomes({
                fallbackNameId: Option.map(
                    Option.liftPredicate(header.minorVersion, (minor) => minor >= 1),
                    () => read(RECORDS.elidedFallback, view, size(RECORDS.stat)).elidedFallbackNameID,
                ),
            }),
        };
    }),
);
const NameTable = Bytes.pipe(
    decodeTable(Schema.Array(NameRecord), 'name records inside the table', (view, { data }) => {
        const { count, storageOffset } = read(RECORDS.name, view, 0);
        return positions(count, size(RECORDS.name), size(RECORDS.nameRecord)).flatMap((at) => {
            const { platformID, encodingID, languageID, nameID, length, stringOffset } = read(RECORDS.nameRecord, view, at);
            const start = storageOffset + stringOffset;
            return start + length <= data.byteLength ? [{ platformId: platformID, encodingId: encodingID, languageId: languageID, nameId: nameID, data: data.subarray(start, start + length) }] : [];
        });
    }),
);
class Tables extends Data.Class<{
    readonly fsType: Option.Option<Embedding>;
    readonly typo: Os2['typo'];
    readonly fixedPitch: boolean;
    readonly bounds: Bounds;
    readonly opticalBounds: Record.ReadonlyRecord<keyof typeof INWARD, ReadonlyMap<number, number>>;
    readonly carets: ReadonlyMap<number, readonly number[]>;
    readonly stat: Stat;
    readonly outlines: Option.Option<typeof Outlines.Type>;
    readonly languages: Languages;
}> {
    static readonly Outlines = Outlines;
    static readonly Embedding = Embedding;
    static readonly AxisValue = AxisValue;
    static readonly Languages = Languages;
    static readonly NamedInstance = NamedInstance;
    static readonly NameRecord = NameRecord;
    static readonly members = (data: Uint8Array, subject: string) => {
        const blob = new Blob(data);
        return Effect.fromOption(
            Option.liftPredicate(
                positions(Face.count(blob), 0, 1).map((index) => new Face(blob, index)),
                Array.isArrayNonEmpty,
            ),
            () => TypographyError.of({ _tag: 'Unreadable' }, subject),
        );
    };
    static readonly instances = (handle: Face) => Effect.map(optional(FvarTable, table(handle, 'fvar')), Option.getOrElse(Array.empty));
    static readonly names = (handle: Face) => Effect.map(optional(NameTable, table(handle, 'name')), Option.getOrElse(Array.empty));
    static readonly of = Effect.fnUntraced(function* (handle: Face, subject: string) {
        const required = <A>(tag: string, schema: Schema.Codec<A, Bytes>) =>
            Effect.flatMap(
                Effect.fromOption(table(handle, tag), () => TypographyError.of({ _tag: 'Unreadable' }, `${tag} table of ${subject}`)),
                Schema.decodeEffect(schema),
            );
        const counted = (tag: string) => Option.map(table(handle, tag), ({ data }) => ({ data, glyphs: handle.glyphCount() }));
        const tags = new Set(handle.tableTags());
        const { os2, ...decoded } = yield* Effect.all({
            os2: optional(Os2Table, table(handle, 'OS/2')),
            fixedPitch: required('post', PostTable),
            bounds: required('head', HeadTable),
            opticalBounds: Effect.map(
                optional(OpbdTable, counted('opbd')),
                Option.getOrElse(() => Record.map(INWARD, () => new Map<number, number>())),
            ),
            carets: Effect.map(
                optional(LcarTable, counted('lcar')),
                Option.getOrElse(() => new Map<number, readonly number[]>()),
            ),
            stat: Effect.map(
                optional(StatTable, table(handle, 'STAT')),
                Option.getOrElse(() => ({ values: [], fallbackNameId: Option.none() })),
            ),
        });
        return new Tables({
            ...decoded,
            fsType: Option.map(os2, Struct.get('embedding')),
            typo: Option.flatMap(os2, Struct.get('typo')),
            outlines: Array.findFirst(Outlines.literals, (tag) => tags.has(tag)),
            languages: Record.map(LANGUAGES, (tag) =>
                Option.fromUndefinedOr(handle.meta(tag)).pipe(
                    Option.map((data) =>
                        UTF8.decode(data)
                            .split(',')
                            .map((language) => language.trim())
                            .filter(String.isNonEmpty),
                    ),
                    Option.getOrElse(Array.empty<string>),
                ),
            ),
        });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const measure = (entries: readonly (readonly [string, keyof typeof TYPES])[]) => {
    const [total, offsets] = Array.mapAccum(entries, 0, (offset, [name, type]) => [offset + TYPES[type].size, [name, offset] as const] as const);
    return { size: total, offsets: Record.fromEntries(offsets) };
};
const LAYOUTS: ReadonlyMap<object, { readonly size: number; readonly offsets: Record.ReadonlyRecord<string, number> }> = new Map(Record.values(RECORDS).map((record: Record.ReadonlyRecord<string, keyof typeof TYPES>) => [record, measure(Record.toEntries(record))] as const));
const offsets = <K extends string>(record: Record.ReadonlyRecord<K, keyof typeof TYPES>) => LAYOUTS.get(record) ?? measure(Record.toEntries(record));
const size = <K extends string>(record: Record.ReadonlyRecord<K, keyof typeof TYPES>) => offsets(record).size;
const read = <K extends string>(record: Record.ReadonlyRecord<K, keyof typeof TYPES>, view: DataView, at: number) => {
    const tableOffsets = offsets(record).offsets;
    return Record.map(record, (type, name) => TYPES[type].read(view, at + (tableOffsets[name] ?? 0)));
};
const table = (handle: Face, tag: string) => Option.map(Option.fromUndefinedOr(handle.referenceTable(tag)), (data) => ({ data }));
const optional = <A, I>(schema: Schema.Codec<A, I>, input: Option.Option<I>) => input.pipe(Option.map(Schema.decodeEffect(schema)), Effect.transposeOption);
const positions = (count: number, start: number, stride: number) =>
    Array.allocate(count)
        .keys()
        .map((index) => start + index * stride)
        .toArray();
const values = (view: DataView, { start, first, count, stride }: { readonly start: number; readonly first: number; readonly count: number; readonly stride: number }) => positions(count, start, stride).map((position, index) => [first + index, TYPES.uint16.read(view, position)] as const);
const units = <K extends string>(view: DataView, at: number, unit: Record.ReadonlyRecord<K, keyof typeof TYPES>) => {
    const { unitSize, nUnits } = read(RECORDS.binarySearch, view, at);
    return positions(nUnits, at + size(RECORDS.binarySearch), unitSize).map((position) => read(unit, view, position));
};
const LOOKUPS = new Map<number, (view: DataView, at: number, glyphs: number) => readonly (readonly [glyph: number, value: number])[]>([
    [0, (view, at, glyphs) => values(view, { start: at + size(RECORDS.lookup), first: 0, count: glyphs, stride: TYPES.uint16.size })],
    [2, (view, at) => units(view, at, RECORDS.segment).flatMap(({ lastGlyph, firstGlyph, value }) => positions(lastGlyph - firstGlyph + 1, firstGlyph, 1).map((glyph) => [glyph, value] as const))],
    [4, (view, at) => units(view, at, RECORDS.segment).flatMap(({ lastGlyph, firstGlyph, value }) => values(view, { start: at + value, first: firstGlyph, count: lastGlyph - firstGlyph + 1, stride: TYPES.uint16.size }))],
    [6, (view, at) => units(view, at, RECORDS.single).map(({ glyph, value }) => [glyph, value] as const)],
    [
        8,
        (view, at) => {
            const { firstGlyph, glyphCount } = read(RECORDS.trimmed, view, at);
            return values(view, { start: at + size(RECORDS.trimmed), first: firstGlyph, count: glyphCount, stride: TYPES.uint16.size });
        },
    ],
    [
        10,
        (view, at) => {
            const { unitSize, firstGlyph, glyphCount } = read(RECORDS.extended, view, at);
            return values(view, { start: at + size(RECORDS.extended), first: firstGlyph, count: glyphCount, stride: unitSize });
        },
    ],
]);
const distances = (view: DataView, glyphs: number) => {
    const { version, format } = read(RECORDS.aat, view, 0);
    const lookup = size(RECORDS.aat);
    const located =
        version === 1 && format === 0
            ? Option.fromUndefinedOr(LOOKUPS.get(read(RECORDS.lookup, view, lookup).format)).pipe(
                  Option.map((entries) => entries(view, lookup, glyphs)),
                  Option.getOrElse(Array.empty),
              )
            : [];
    return located.filter(([glyph, offset]) => glyph < glyphs && offset !== 0);
};
const AXIS_VALUES = new Map<number, (view: DataView, at: number) => readonly (readonly [axis: number, location: typeof Location.Encoded])[]>([
    [
        1,
        (view, at) => {
            const { axisIndex, value } = read(RECORDS.pointValue, view, at);
            return [[axisIndex, { _tag: 'Point', value }]];
        },
    ],
    [
        2,
        (view, at) => {
            const { axisIndex, nominalValue, rangeMinValue, rangeMaxValue } = read(RECORDS.rangeValue, view, at);
            return [[axisIndex, { _tag: 'Range', min: rangeMinValue, nominal: nominalValue, max: rangeMaxValue }]];
        },
    ],
    [
        3,
        (view, at) => {
            const { axisIndex, value, linkedValue } = read(RECORDS.linkedValue, view, at);
            return [[axisIndex, { _tag: 'Point', value, linked: linkedValue }]];
        },
    ],
    [
        4,
        (view, at) =>
            positions(read(RECORDS.combinedValue, view, at).axisCount, at + size(RECORDS.combinedValue), size(RECORDS.axisValueRecord)).map((record) => {
                const { axisIndex, value } = read(RECORDS.axisValueRecord, view, record);
                return [axisIndex, { _tag: 'Point', value }] as const;
            }),
    ],
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tables };
