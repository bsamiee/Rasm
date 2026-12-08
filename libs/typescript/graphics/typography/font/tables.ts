import { Array, Data, Effect, Number, Option, Order, Record, Schema, SchemaGetter, SchemaIssue, String, Struct } from 'effect';
import { Blob, Face } from 'harfbuzzjs';
import { TypographyError } from '#/errors';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TYPES = {
    int16: { size: 2, read: (view: DataView, at: number) => view.getInt16(at) },
    uint16: { size: 2, read: (view: DataView, at: number) => view.getUint16(at) },
    uint32: { size: 4, read: (view: DataView, at: number) => view.getUint32(at) },
    fixed: { size: 4, read: (view: DataView, at: number) => view.getInt32(at) / 0x1_00_00 },
    tag: { size: 4, read: (view: DataView, at: number) => view.getUint32(at) },
    longDateTime: { size: 8, read: (view: DataView, at: number) => view.getInt32(at) * 2 ** 32 + view.getUint32(at + 4) },
} as const;
const RECORDS = {
    os2: { version: 'uint16', xAvgCharWidth: 'int16', usWeightClass: 'uint16', usWidthClass: 'uint16', fsType: 'uint16' },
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
    jstf: { majorVersion: 'uint16', minorVersion: 'uint16', jstfScriptCount: 'uint16' },
    jstfScriptRecord: { jstfScriptTag: 'tag', jstfScriptOffset: 'uint16' },
    jstfScript: { extenderGlyphOffset: 'uint16', defJstfLangSysOffset: 'uint16', jstfLangSysCount: 'uint16' },
    extenderGlyph: { glyphCount: 'uint16' },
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
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, keyof typeof TYPES>>;
const USAGE = { editable: 0x00_08, preview: 0x00_04, restricted: 0x00_02 } as const;
const [NO_SUBSETTING, BITMAP_ONLY, OLDER_SIBLING_FONT_ATTRIBUTE, ELIDABLE_AXIS_VALUE_NAME, NO_NAME] = [0x01_00, 0x02_00, 0x00_01, 0x00_02, 0xff_ff] as const;
const INWARD = { left: 1, right: -1 } as const;
const OUTLINES = { glyf: 'loca', 'CFF ': 'CFF ', CFF2: 'CFF2' } as const;
const LANGUAGES = { design: 'dlng', supported: 'slng' } as const;
const UTF8 = new TextDecoder();

// --- [MODELS] --------------------------------------------------------------------------

const Outlines = Schema.Literals(Record.keys(OUTLINES));
class Embedding extends Schema.Opaque<Embedding>()(Schema.Struct({ permission: Schema.Literals(['installable', ...Record.keys(USAGE)]), subsetting: Schema.Boolean, outlines: Schema.Boolean })) {}
class Bounds extends Schema.Opaque<Bounds>()(Schema.Struct(Struct.Record(['minX', 'minY', 'maxX', 'maxY'], Schema.Finite))) {}
const Location = Schema.TaggedUnion({ Point: { value: Schema.Finite, linked: Schema.OptionFromOptionalKey(Schema.Finite) }, Range: Struct.Record(['min', 'nominal', 'max'], Schema.Finite) });
class AxisValue extends Schema.Opaque<AxisValue>()(Schema.Struct({ values: Schema.Record(Schema.String, Location), nameId: Schema.Int, ordering: Schema.Int, ...Struct.Record(['elidable', 'olderSibling'], Schema.Boolean) })) {}
class Stat extends Schema.Opaque<Stat>()(Schema.Struct({ values: Schema.Array(AxisValue), fallbackNameId: Schema.OptionFromOptionalKey(Schema.Int) })) {}
class Languages extends Schema.Opaque<Languages>()(Schema.Struct(Struct.Record(Record.keys(LANGUAGES), Schema.Array(Schema.String)))) {}
class NamedInstance extends Schema.Opaque<NamedInstance>()(Schema.Struct({ subfamilyNameId: Schema.Int, postscriptNameId: Schema.OptionFromOptionalKey(Schema.Int), coordinates: Schema.Array(Schema.Finite) })) {}
class Bytes extends Schema.Opaque<Bytes>()(Schema.Struct({ data: Schema.Uint8Array })) {}
const decodeTable = <I extends Bytes, A>(expected: string, parse: (view: DataView, input: I) => A) =>
    SchemaGetter.transformEffect((input: I) => Effect.try({ try: () => parse(new DataView(input.data.buffer, input.data.byteOffset, input.data.byteLength), input), catch: () => new SchemaIssue.InvalidValue({ expected }) }));
const Os2Table = Bytes.pipe(
    Schema.decodeTo(Embedding, {
        decode: decodeTable('OS/2 fsType inside the table', (view) => {
            const { fsType } = read(RECORDS.os2, view, 0);
            return {
                permission: Option.match(
                    Record.findFirst(USAGE, (bit) => (fsType & bit) !== 0),
                    { onNone: () => 'installable' as const, onSome: ([permission]) => permission },
                ),
                subsetting: (fsType & NO_SUBSETTING) === 0,
                outlines: (fsType & BITMAP_ONLY) === 0,
            };
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const PostTable = Bytes.pipe(Schema.decodeTo(Schema.Boolean, { decode: decodeTable('post isFixedPitch inside the table', (view) => read(RECORDS.post, view, 0).isFixedPitch !== 0), encode: SchemaGetter.forbiddenEncoding }));
const HeadTable = Bytes.pipe(
    Schema.decodeTo(Bounds, {
        decode: decodeTable('head bounds inside the table', (view) => Struct.renameKeys(Struct.pick(read(RECORDS.head, view, 0), ['xMin', 'yMin', 'xMax', 'yMax']), { xMin: 'minX', yMin: 'minY', xMax: 'maxX', yMax: 'maxY' })),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const JstfTable = Bytes.pipe(
    Schema.decodeTo(Schema.Record(Schema.String, Schema.Array(Schema.Int)), {
        decode: decodeTable('JSTF extender offsets inside the table', (view) =>
            Record.fromEntries(
                positions(read(RECORDS.jstf, view, 0).jstfScriptCount, size(RECORDS.jstf), size(RECORDS.jstfScriptRecord)).map((at) => {
                    const { jstfScriptTag, jstfScriptOffset } = read(RECORDS.jstfScriptRecord, view, at);
                    const extender = jstfScriptOffset + read(RECORDS.jstfScript, view, jstfScriptOffset).extenderGlyphOffset;
                    return [tagName(jstfScriptTag), extender === jstfScriptOffset ? [] : values(view, { start: extender + size(RECORDS.extenderGlyph), first: 0, count: read(RECORDS.extenderGlyph, view, extender).glyphCount, stride: TYPES.uint16.size }).map(([, glyph]) => glyph)] as const;
                }),
            ),
        ),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const FvarTable = Bytes.pipe(
    Schema.decodeTo(Schema.Array(NamedInstance), {
        decode: decodeTable('fvar instance records inside the table', (view) => {
            const { axesArrayOffset, axisCount, axisSize, instanceCount, instanceSize } = read(RECORDS.fvar, view, 0);
            const named = size(RECORDS.instanceRecord) + axisCount * size(RECORDS.coordinate) + size(RECORDS.postScriptName) <= instanceSize;
            return positions(instanceCount, axesArrayOffset + axisCount * axisSize, instanceSize).map((at) => {
                const coordinates = at + size(RECORDS.instanceRecord);
                const postscriptNameId = Option.liftPredicate(coordinates + axisCount * size(RECORDS.coordinate), () => named).pipe(
                    Option.map((postscript) => read(RECORDS.postScriptName, view, postscript).postScriptNameID),
                    Option.filter((id) => id !== NO_NAME),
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
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const Distances = Bytes.mapFields(Struct.assign({ glyphs: Schema.Int }));
const OpbdTable = Distances.pipe(
    Schema.decodeTo(Schema.Struct(Struct.Record(Record.keys(INWARD), Schema.ReadonlyMap(Schema.Int, Schema.Int))), {
        decode: decodeTable('opbd offsets inside the table', (view, { glyphs }: typeof Distances.Type) => {
            const bounds = distances(view, glyphs).map(([glyph, offset]) => [glyph, read(RECORDS.opticalBounds, view, offset)] as const);
            return Record.map(INWARD, (inward, side) => new Map(bounds.map(([glyph, sides]) => [glyph, inward * sides[side]] as const).filter(([, adjustment]) => adjustment !== 0)));
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const LcarTable = Distances.pipe(
    Schema.decodeTo(Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.Int)), {
        decode: decodeTable(
            'lcar offsets inside the table',
            (view, { glyphs }: typeof Distances.Type) => new Map(distances(view, glyphs).map(([glyph, offset]) => [glyph, positions(read(RECORDS.ligatureCarets, view, offset).count, offset + size(RECORDS.ligatureCarets), TYPES.int16.size).map((at) => TYPES.int16.read(view, at))] as const)),
        ),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const StatTable = Bytes.pipe(
    Schema.decodeTo(Stat, {
        decode: decodeTable('STAT axis value offsets inside the table', (view) => {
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
                            values: Record.fromEntries(located.map(([{ axisTag }, location]) => [tagName(axisTag), location] as const)),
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
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
class Tables extends Data.Class<{
    readonly fsType: Option.Option<Embedding>;
    readonly fixedPitch: boolean;
    readonly bounds: Bounds;
    readonly extenders: Record.ReadonlyRecord<string, readonly number[]>;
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
    static readonly members = (data: Uint8Array, subject: string) => {
        const blob = new Blob(data);
        return Effect.fromOption(
            Option.liftPredicate(
                positions(Face.count(blob), 0, 1).map((index) => new Face(blob, index)),
                Array.isArrayNonEmpty,
            ),
            () => TypographyError.unreadable(subject)(),
        );
    };
    static readonly instances = (handle: Face) => Effect.map(optional(FvarTable, table(handle, 'fvar')), Option.getOrElse(Array.empty));
    static readonly of = Effect.fnUntraced(function* (handle: Face, subject: string) {
        const required = <A>(tag: string, schema: Schema.Codec<A, Bytes>) =>
            Effect.flatMap(
                Effect.fromOption(table(handle, tag), () => TypographyError.unreadable(`${tag} table of ${subject}`)()),
                Schema.decodeEffect(schema),
            );
        const counted = (tag: string) => Option.map(table(handle, tag), ({ data }) => ({ data, glyphs: handle.glyphCount() }));
        const decoded = yield* Effect.all({
            fsType: optional(Os2Table, table(handle, 'OS/2')),
            fixedPitch: required('post', PostTable),
            bounds: required('head', HeadTable),
            extenders: Effect.map(optional(JstfTable, table(handle, 'JSTF')), Option.getOrElse(Record.empty)),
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
            outlines: Record.findFirst(OUTLINES, (marker) => Option.isSome(table(handle, marker))).pipe(Option.map(([outlines]) => outlines)),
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

const size = (record: Record.ReadonlyRecord<string, keyof typeof TYPES>) => Number.sumAll(Record.values(record).map((type) => TYPES[type].size));
const read = <K extends string>(record: Record.ReadonlyRecord<K, keyof typeof TYPES>, view: DataView, at: number) => Record.map(record, (type, name) => TYPES[type].read(view, at + size(Record.fromEntries(Array.takeWhile(Record.toEntries(record), ([key]) => key !== name)))));
const table = (handle: Face, tag: string) => Option.map(Option.fromUndefinedOr(handle.referenceTable(tag)), (data) => ({ data }));
const optional = <A, I>(schema: Schema.Codec<A, I>, input: Option.Option<I>) => input.pipe(Option.map(Schema.decodeEffect(schema)), Effect.transposeOption);
const positions = (count: number, start: number, stride: number) =>
    Array.allocate(count)
        .keys()
        .map((index) => start + index * stride)
        .toArray();
const tagName = (tag: number) => UTF8.decode(Uint8Array.from([24, 16, 8, 0], (shift) => (tag >>> shift) & 0xff));
const values = (view: DataView, { start, first, count, stride }: { readonly start: number; readonly first: number; readonly count: number; readonly stride: number }) => positions(count, start, stride).map((position, index) => [first + index, TYPES.uint16.read(view, position)] as const);
const units = (view: DataView, at: number) => {
    const { unitSize, nUnits } = read(RECORDS.binarySearch, view, at);
    return positions(nUnits, at + size(RECORDS.binarySearch), unitSize);
};
const LOOKUPS = new Map<number, (view: DataView, at: number, glyphs: number) => readonly (readonly [glyph: number, value: number])[]>([
    [0, (view, at, glyphs) => values(view, { start: at + size(RECORDS.lookup), first: 0, count: glyphs, stride: TYPES.uint16.size })],
    [
        2,
        (view, at) =>
            units(view, at).flatMap((unit) => {
                const { lastGlyph, firstGlyph, value } = read(RECORDS.segment, view, unit);
                return positions(lastGlyph - firstGlyph + 1, firstGlyph, 1).map((glyph) => [glyph, value] as const);
            }),
    ],
    [
        4,
        (view, at) =>
            units(view, at).flatMap((unit) => {
                const { lastGlyph, firstGlyph, value } = read(RECORDS.segment, view, unit);
                return values(view, { start: at + value, first: firstGlyph, count: lastGlyph - firstGlyph + 1, stride: TYPES.uint16.size });
            }),
    ],
    [
        6,
        (view, at) =>
            units(view, at).map((unit) => {
                const { glyph, value } = read(RECORDS.single, view, unit);
                return [glyph, value] as const;
            }),
    ],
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
