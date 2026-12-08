import { Array, Effect, Function, Number, Option, Record, Schema, SchemaGetter, SchemaIssue, Struct } from 'effect';
import { Direction, type Face, Feature, type FeatureNameIds, type Font } from 'harfbuzzjs';
import type { Names } from '#/font/names';
import { Tables } from '#/font/tables';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [CHOOSABLE, STYLISTIC, VARIANT] = [/^(?:aalt|salt|cv\d{2})$/u, /^ss\d{2}$/u, /^cv\d{2}$/u] as const;
const EXCLUSIVE: readonly (readonly (readonly string[])[])[] = [
    [['lnum'], ['onum']],
    [['pnum'], ['tnum']],
    [['frac'], ['afrc']],
    [['subs'], ['sups']],
    [['smcp'], ['c2sc', 'smcp'], ['pcap'], ['c2pc', 'pcap'], ['unic'], ['titl']],
    [['jp78'], ['jp83'], ['jp90'], ['jp04'], ['smpl'], ['trad']],
    [['fwid'], ['pwid']],
];
const RIVALS = new Map(EXCLUSIVE.flatMap((values) => values.flat().map((tag) => [tag, new Set(values.flat()).difference(new Set(values.filter((value) => value.includes(tag)).flat()))] as const)));
const LABELS = { name: 'uiLabelNameId', tooltip: 'uiTooltipTextNameId', sample: 'sampleTextNameId' } as const satisfies Record.ReadonlyRecord<string, keyof FeatureNameIds>;
const SIDES = { left: { feature: 'lfbd', direction: Direction.LTR, inward: 1 }, right: { feature: 'rtbd', direction: Direction.RTL, inward: -1 } } as const;
const TYPES = {
    int16: { size: 2, read: (view: DataView, at: number) => view.getInt16(at) },
    uint16: { size: 2, read: (view: DataView, at: number) => view.getUint16(at) },
    uint24: { size: 3, read: (view: DataView, at: number) => view.getUint16(at) * 0x1_00 + view.getUint8(at + 2) },
    uint32: { size: 4, read: (view: DataView, at: number) => view.getUint32(at) },
} as const;
const RECORDS = {
    gsub: { type: 'uint16', fields: ['majorVersion', 'minorVersion', 'scriptListOffset', 'featureListOffset'] },
    featureList: { type: 'uint16', fields: ['featureCount'] },
    featureTag: { type: 'uint32', fields: ['featureTag'] },
    featureOffset: { type: 'uint16', fields: ['featureOffset'] },
    feature: { type: 'uint16', fields: ['featureParamsOffset'] },
    characterVariant: { type: 'uint16', fields: ['format', 'featUiLabelNameId', 'featUiTooltipTextNameId', 'sampleTextNameId', 'numNamedParameters', 'firstParamUiLabelNameId', 'charCount'] },
    opbd: { type: 'uint16', fields: ['majorVersion', 'minorVersion', 'format'] },
    lookup: { type: 'uint16', fields: ['format'] },
    binarySearch: { type: 'uint16', fields: ['format', 'unitSize', 'nUnits', 'searchRange', 'entrySelector', 'rangeShift'] },
    segment: { type: 'uint16', fields: ['lastGlyph', 'firstGlyph', 'value'] },
    single: { type: 'uint16', fields: ['glyph', 'value'] },
    trimmed: { type: 'uint16', fields: ['format', 'firstGlyph', 'glyphCount'] },
    extended: { type: 'uint16', fields: ['format', 'unitSize', 'firstGlyph', 'glyphCount'] },
    opticalBounds: { type: 'int16', fields: ['left', 'top', 'right', 'bottom'] },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeTable = <I extends { readonly data: Uint8Array }, A>(expected: string, parse: (view: DataView, input: I) => A) =>
    SchemaGetter.transformEffect((input: I) => Effect.try({ try: () => parse(new DataView(input.data.buffer, input.data.byteOffset, input.data.byteLength), input), catch: () => new SchemaIssue.InvalidValue({ expected }) }));
const VariantCharacters = Schema.Struct({ data: Schema.Uint8Array, features: Schema.Array(Schema.Int) }).pipe(
    Schema.decodeTo(Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.String.check(Schema.isPattern(/^\P{Cs}$/u)))), {
        decode: decodeTable('GSUB FeatureParams offsets inside the table', (view, { features }: { readonly data: Uint8Array; readonly features: readonly number[] }): ReadonlyMap<number, readonly string[]> => {
            const list = read(RECORDS.gsub, view, 0).featureListOffset;
            return new Map(
                features.flatMap((index) => {
                    const record = list + size(RECORDS.featureList) + index * (size(RECORDS.featureTag) + size(RECORDS.featureOffset));
                    const feature = list + read(RECORDS.featureOffset, view, record + size(RECORDS.featureTag)).featureOffset;
                    const { featureParamsOffset } = read(RECORDS.feature, view, feature);
                    const params = feature + featureParamsOffset;
                    return featureParamsOffset === 0 ? [] : [[index, positions(read(RECORDS.characterVariant, view, params).charCount, params + size(RECORDS.characterVariant), TYPES.uint24.size).map((at) => String.fromCodePoint(TYPES.uint24.read(view, at)))] as const];
                }),
            );
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const OpticalBoundsTable = Schema.Struct({ data: Schema.Uint8Array, glyphs: Schema.Int }).pipe(
    Schema.decodeTo(Schema.Struct(Record.map(SIDES, () => Schema.ReadonlyMap(Schema.Int, Schema.Int))), {
        decode: decodeTable('opbd offsets inside the table', (view, { glyphs }: { readonly data: Uint8Array; readonly glyphs: number }): Record.ReadonlyRecord<keyof typeof SIDES, ReadonlyMap<number, number>> => {
            const { majorVersion, format } = read(RECORDS.opbd, view, 0);
            const lookup = size(RECORDS.opbd);
            const located =
                majorVersion === 1 && format === 0
                    ? Option.fromUndefinedOr(LOOKUPS.get(read(RECORDS.lookup, view, lookup).format)).pipe(
                          Option.map((values) => values(view, lookup, glyphs)),
                          Option.getOrElse(Array.empty),
                      )
                    : [];
            const bounds = located.filter(([glyph, offset]) => glyph < glyphs && offset !== 0).map(([glyph, offset]) => [glyph, read(RECORDS.opticalBounds, view, offset)] as const);
            return Record.map(SIDES, ({ inward }, side) => new Map(bounds.map(([glyph, sides]) => [glyph, inward * sides[side]] as const).filter(([, adjustment]) => adjustment !== 0)));
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
);
const LayoutTable = Schema.Literals(['GSUB', 'GPOS']);
const Substitution = Schema.Struct({ coverage: Schema.ReadonlySet(Schema.Int), alternates: Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.Int)) });
const Bounds = Schema.TaggedUnion({ Lookups: { indexes: Schema.NonEmptyArray(Schema.Int) }, Distances: { adjustments: Schema.ReadonlyMap(Schema.Int, Schema.Int) } });
class Layout extends Schema.Class<Layout, { readonly brand: unique symbol }>('Layout')({
    features: Schema.Array(Schema.Struct({ tag: Schema.String, ...Record.map(LABELS, () => Schema.OptionFromOptionalKey(Schema.String)), ...Struct.Record(['parameters', 'characters', 'rivals'], Schema.Array(Schema.String)) })),
    languageSystems: Schema.Array(Schema.Struct({ table: LayoutTable, script: Schema.String, language: Schema.OptionFromOptionalKey(Schema.String), features: Schema.Array(Schema.String) })),
    substitutions: Schema.ReadonlyMap(Schema.String, Substitution).pipe(Schema.encodeTo(Schema.optionalKey(Schema.Never), { decode: SchemaGetter.forbidden(() => 'Encoded layout omits substitutions'), encode: SchemaGetter.omit() })),
    bounds: Schema.Struct(Record.map(SIDES, () => Schema.OptionFromOptionalKey(Bounds))),
}) {
    static readonly justificationAlternates = 'jalt';
    static readonly of = Effect.fn('Layout.of')(function* (handle: Face, names: Names, tables: Tables) {
        const records = LayoutTable.literals.flatMap((table) => handle.getTableFeatureTags(table).map((tag, at) => ({ table, tag, at, lookups: handle.getFeatureLookups(table, at), ids: Option.fromUndefinedOr(handle.getFeatureNameIds(table, at)) })));
        const characters = yield* tableBytes(tables, 'GSUB').pipe(
            Option.map((data) => Schema.decodeEffect(VariantCharacters)({ data, features: records.filter(({ table, tag }) => table === 'GSUB' && VARIANT.test(tag)).map(Struct.get('at')) })),
            Effect.transposeOption,
        );
        const distances = yield* tableBytes(tables, 'opbd').pipe(
            Option.map((data) => Schema.decodeEffect(OpticalBoundsTable)({ data, glyphs: tables.numGlyphs })),
            Effect.transposeOption,
        );
        const substituting = records.filter(({ table, tag }) => table === 'GSUB' && (tag === Layout.justificationAlternates || CHOOSABLE.test(tag) || STYLISTIC.test(tag)));
        const subtables = yield* Tables.decodeLookups(tables, Array.dedupe(substituting.flatMap(Struct.get('lookups'))));
        const substitutions = new Map(
            Record.collect(Array.groupBy(substituting, Struct.get('tag')), (tag, rows) => {
                const found = rows.flatMap(Struct.get('lookups')).flatMap((index) => subtables.get(index) ?? []);
                return [tag, { coverage: new Set(found.flatMap(Struct.get('coverage'))), alternates: new Map(found.flatMap(({ coverage, alternates }) => Array.zip(coverage, alternates)).toReversed()) }] as const;
            }),
        );
        const unlabeled = { ...Record.map(LABELS, () => Option.none<string>()), parameters: Array.empty<string>(), characters: Array.empty<string>() };
        const labeled = records.map(({ table, tag, at, ids }) => ({
            tag,
            labels: Option.map(ids, (named) => ({
                ...Record.map(LABELS, (key) => names.findById(named[key])),
                parameters: Array.getSomes(named.paramUiLabelNameIds.map((id) => names.findById(id))),
                characters:
                    table === 'GSUB'
                        ? characters.pipe(
                              Option.flatMapNullishOr((variants) => variants.get(at)),
                              Option.getOrElse(Array.empty),
                          )
                        : [],
            })),
        }));
        const grouped = Array.groupBy([...labeled, ...tables.availableFeatures.map((tag) => ({ tag, labels: Option.none() }))], Struct.get('tag'));
        return Layout.make({
            features: Record.collect(grouped, (tag, rows) => ({
                tag,
                ...Option.getOrElse(Option.firstSomeOf(rows.map(Struct.get('labels'))), Function.constant(unlabeled)),
                rivals: Record.keys(grouped).filter(
                    (other) =>
                        other !== tag &&
                        ((RIVALS.get(tag)?.has(other) ?? false) || (STYLISTIC.test(tag) && STYLISTIC.test(other) && Option.exists(Option.all([Option.fromUndefinedOr(substitutions.get(tag)), Option.fromUndefinedOr(substitutions.get(other))]), ([own, rival]) => !own.coverage.isDisjointFrom(rival.coverage)))),
                ),
            })),
            languageSystems: LayoutTable.literals
                .flatMap((table) => handle.getTableScriptTags(table).map((script, at) => ({ table, script, at })))
                .flatMap(({ table, script, at }) =>
                    [[Option.none<string>(), 0xff_ff] as const, ...handle.getScriptLanguageTags(table, at).map((language, index) => [Option.some(language), index] as const)].map(([language, index]) => ({ table, script, language, features: handle.getLanguageFeatureTags(table, at, index) })),
                ),
            substitutions,
            bounds: Record.map(SIDES, ({ feature }, side) =>
                Option.firstSomeOf([
                    Array.match(Array.dedupe(records.filter(({ table, tag }) => table === 'GPOS' && tag === feature).flatMap(Struct.get('lookups'))), { onEmpty: Option.none, onNonEmpty: (indexes) => Option.some(Bounds.cases.Lookups.make({ indexes })) }),
                    distances.pipe(
                        Option.flatMap((sides) => Option.liftPredicate(sides[side], (adjustments) => adjustments.size > 0)),
                        Option.map((adjustments) => Bounds.cases.Distances.make({ adjustments })),
                    ),
                ]),
            ),
        });
    });

    choices({ glyphs }: ShapedText) {
        const choosable = this.substitutions
            .keys()
            .filter((tag) => CHOOSABLE.test(tag))
            .toArray();
        return Array.cartesian(glyphs, choosable).flatMap(([{ glyph, cluster }, tag]) => this.variants(tag, glyph).map((alternate, index) => ({ cluster, glyph: alternate, feature: new Feature(tag, index + 1, cluster, cluster + 1) })));
    }
    covers(tag: string, glyph: number) {
        return this.substitutions.get(tag)?.coverage.has(glyph) ?? false;
    }
    variants(tag: string, glyph: number): readonly number[] {
        return this.substitutions.get(tag)?.alternates.get(glyph) ?? [];
    }
    exclusive(features: Record.ReadonlyRecord<string, number | null>) {
        const rivals = Record.fromIterableWith(this.features, ({ tag, rivals: unset }) => [tag, unset] as const);
        const unsets = Record.toEntries(features).flatMap(([tag, value]) => (value !== null && value > 0 ? Option.getOrElse(Record.get(rivals, tag), Array.empty<string>).map((rival) => [rival, null] as const) : []));
        return { ...Record.fromEntries(unsets), ...features };
    }
    opticalBound(font: Font, glyph: number, side: keyof typeof SIDES) {
        return this.bounds[side].pipe(
            Option.map(Bounds.match({ Lookups: ({ indexes }) => Number.sumAll(indexes.map((index) => font.getLookupOpticalBound(index, SIDES[side].direction, glyph))), Distances: ({ adjustments }) => adjustments.get(glyph) ?? 0 })),
            Option.map((units) => units / font.face.upem),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const size = ({ type, fields }: { readonly type: keyof typeof TYPES; readonly fields: readonly string[] }) => fields.length * TYPES[type].size;
const read = <const Fields extends readonly string[]>({ type, fields }: { readonly type: keyof typeof TYPES; readonly fields: Fields }, view: DataView, at: number) => Record.map(Struct.Record(fields, TYPES[type]), (reader, name) => reader.read(view, at + fields.indexOf(name) * reader.size));
const positions = (count: number, start: number, stride: number) =>
    Array.allocate(count)
        .keys()
        .map((index) => start + index * stride)
        .toArray();
const tableBytes = ({ stream, directory }: Tables, tag: string) =>
    Record.get(directory.tables, tag).pipe(
        Option.filter(({ length }) => length > 0),
        Option.map(({ offset, length }) => stream.buffer.subarray(offset, offset + length)),
    );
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { Layout };
