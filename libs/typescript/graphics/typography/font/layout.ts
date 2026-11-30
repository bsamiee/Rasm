import { Array, Effect, Function, Option, Record, Schema, SchemaGetter, Struct } from 'effect';
import { type Face, Feature, type FeatureNameIds } from 'harfbuzzjs';
import { TypographyError } from '#/font/error';
import type { Member } from '#/font/member';
import type { Names } from '#/font/names';
import { Lookup, type Tables } from '#/font/tables';
import type { Span } from '#/shaping/segmentation';
import { ShapedText } from '#/shaping/shaped-text';
import type { TextStyle } from '#/style/text';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHOOSABLE = /^(?:aalt|salt|cv\d{2})$/u;
const STYLISTIC = /^ss\d{2}$/u;
const VARIANT = /^cv\d{2}$/u;
const EXCLUSIVE: readonly ReadonlySet<string>[] = [new Set(['lnum', 'onum']), new Set(['pnum', 'tnum'])];
const LABELS = { name: 'uiLabelNameId', tooltip: 'uiTooltipTextNameId', sample: 'sampleTextNameId' } as const satisfies Record.ReadonlyRecord<string, keyof FeatureNameIds>;

// --- [MODELS] --------------------------------------------------------------------------

const LayoutTable = Schema.Literals(['GSUB', 'GPOS']);
const Substitution = Schema.Struct({ coverage: Schema.ReadonlySet(Schema.Int), alternates: Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.Int)) });
class Layout extends Schema.Class<Layout, { readonly brand: unique symbol }>('Layout')({
    features: Schema.Array(
        Schema.Struct({
            tag: Schema.String,
            ...Record.map(LABELS, () => Schema.OptionFromOptionalKey(Schema.String)),
            parameters: Schema.Array(Schema.String).annotate({ description: 'cvNN named parameter labels' }),
            characters: Schema.Array(Schema.String).annotate({ description: 'cvNN characters the variant serves' }),
            rivals: Schema.Array(Schema.String).annotate({ description: 'Features enabling this one unsets: the other figure form or spacing, and stylistic sets substituting a glyph this set substitutes' }),
        }),
    ).annotate({ description: 'GSUB, GPOS, AAT, and kern features, ssNN FeatureParams naming a label, cvNN a label, tooltip, sample text, parameters and characters' }),
    languageSystems: Schema.Array(Schema.Struct({ table: LayoutTable, script: Schema.String, language: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Script default when absent' })), features: Schema.Array(Schema.String) })).annotate({
        description: 'Features each GSUB and GPOS language system enables (locl, vert)',
    }),
    substitutions: Schema.ReadonlyMap(Schema.String, Substitution)
        .pipe(Schema.encodeTo(Schema.optionalKey(Schema.Never), { decode: SchemaGetter.forbidden(() => 'Encoded layout omits substitutions'), encode: SchemaGetter.omit() }))
        .annotate({ description: 'GSUB coverage and alternates of aalt, salt, jalt, cvNN and ssNN by tag' }),
}) {
    static readonly justificationAlternates = 'jalt';
    static readonly Choice = Schema.Struct({ cluster: Schema.Int, glyph: Schema.Int, feature: Schema.String }).annotate({ description: 'Alternate glyph of one shaped cluster, feature selecting it in run features' });
    static readonly kerning = (face: Parameters<typeof ShapedText.of>[0], run: typeof ShapedText.Run.Type, settings?: TextStyle) => {
        const shaped = (features: readonly Feature[]) => {
            const { glyphs } = ShapedText.of(face, { ...run, features }, settings);
            const [, inked] = Array.mapAccum(glyphs, 0, (pen, { xAdvance, xOffset }) => [pen + xAdvance, pen + xOffset] as const);
            return { glyphs, inked };
        };
        const { glyphs, inked } = shaped(run.features);
        const drift = Array.zipWith(inked, shaped([...run.features, new Feature('kern', 0)]).inked, (kerned, unkerned) => kerned - unkerned);
        const edges = (span: Span) => Option.all({ first: Array.findFirstIndex(glyphs, ({ cluster }) => span.contains(cluster)), last: Array.findLastIndex(glyphs, ({ cluster }) => span.contains(cluster)) });
        return (preceding: Span, following: Span) =>
            Option.match(Option.all([edges(preceding), edges(following)]), {
                onNone: () => 0,
                onSome: ([own, next]) => {
                    const [left, right] = own.first < next.first ? [own, next] : [next, own];
                    return Array.getUnsafe(drift, right.first) - Array.getUnsafe(drift, left.last);
                },
            });
    };
    static readonly of = Effect.fn('Layout.of')(function* ({ handle, sfnt, names }: Pick<Member, 'handle' | 'sfnt' | 'names'>, tables: Tables) {
        const records = yield* Effect.try({ try: () => featureRecords(handle, names), catch: TypographyError.unreadable('GSUB FeatureParams') });
        const substituting = records.filter(({ table, tag }) => table === 'GSUB' && (tag === Layout.justificationAlternates || CHOOSABLE.test(tag) || STYLISTIC.test(tag)));
        const indexes = Array.dedupe(substituting.flatMap(Struct.get('lookups')));
        const decoded = yield* Effect.forEach(Option.match(tables.GSUB, { onNone: () => [], onSome: ({ lookupList }) => indexes.map((index) => lookupList.get(index)) }), (table) => Schema.decodeUnknownEffect(Lookup)(table));
        const subtables = new Map(Array.zip(indexes, decoded.map(Struct.get('subTables'))));
        const substitutions = new Map(Record.collect(Array.groupBy(substituting, Struct.get('tag')), (tag, rows) => [tag, substitutionOf(rows.flatMap(Struct.get('lookups')), subtables)] as const));
        const unlabeled = { ...Record.map(LABELS, () => Option.none<string>()), parameters: Array.empty<string>(), characters: Array.empty<string>() };
        const grouped = Array.groupBy([...records, ...sfnt.availableFeatures.map((tag) => ({ tag, labels: Option.none() }))], Struct.get('tag'));
        return Layout.make({
            features: Record.collect(grouped, (tag, rows) => ({
                tag,
                ...Option.getOrElse(Option.firstSomeOf(rows.map(Struct.get('labels'))), Function.constant(unlabeled)),
                rivals: rivalsOf(substitutions, Record.keys(grouped), tag),
            })),
            languageSystems: languageSystems(handle),
            substitutions,
        });
    });

    choices({ glyphs }: ShapedText) {
        const choosable = this.substitutions
            .keys()
            .filter((tag) => CHOOSABLE.test(tag))
            .toArray();
        return Array.cartesian(glyphs, choosable).flatMap(([{ glyph, cluster }, tag]) => this.variants(tag, glyph).map((alternate, index) => ({ cluster, glyph: alternate, feature: new Feature(tag, index + 1, cluster, cluster + 1).toString() })));
    }
    covers(tag: string, glyph: number) {
        return this.substitutions.get(tag)?.coverage.has(glyph) ?? false;
    }
    variants(tag: string, glyph: number): readonly number[] {
        return this.substitutions.get(tag)?.alternates.get(glyph) ?? [];
    }
    exclusive(features: Record.ReadonlyRecord<string, number | null>) {
        const rivals = Record.fromIterableWith(this.features, ({ tag, rivals: unset }) => [tag, unset] as const);
        return Record.fromEntries(Record.toEntries(features).flatMap(([tag, value]) => [...(value !== null && value > 0 ? Option.getOrElse(Record.get(rivals, tag), Array.empty<string>).map((rival) => [rival, null] as const) : []), [tag, value] as const]));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const featureRecords = (handle: Face, names: Names) => {
    const gsub = Option.map(Option.fromUndefinedOr(handle.referenceTable('GSUB')), (bytes) => new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength));
    return LayoutTable.literals.flatMap((table) => handle.getTableFeatureTags(table).map((tag, at) => featureRecord(handle, names, gsub, { table, tag, at })));
};
const featureRecord = (handle: Face, names: Names, gsub: Option.Option<DataView>, { table, tag, at }: { readonly table: Layout['languageSystems'][number]['table']; readonly tag: string; readonly at: number }) => ({
    table,
    tag,
    lookups: handle.getFeatureLookups(table, at),
    labels: Option.map(Option.fromUndefinedOr(handle.getFeatureNameIds(table, at)), (ids) => ({
        ...Record.map(LABELS, (key) => names.findById(ids[key])),
        parameters: Array.getSomes(ids.paramUiLabelNameIds.map((id) => names.findById(id))),
        characters: table === 'GSUB' && VARIANT.test(tag) ? Option.match(gsub, { onNone: Array.empty<string>, onSome: (view) => charactersAt(view, at) }) : [],
    })),
});
const charactersAt = (gsub: DataView, featureIndex: number): readonly string[] => {
    const { featureListOffset, featureCount, featureRecordSize, featureOffset, charCount, character, uint24, byteValues } = { featureListOffset: 6, featureCount: 2, featureRecordSize: 6, featureOffset: 4, charCount: 12, character: 14, uint24: 3, byteValues: 0x1_00 } as const;
    const list = gsub.getUint16(featureListOffset);
    const feature = list + gsub.getUint16(list + featureCount + featureIndex * featureRecordSize + featureOffset);
    const params = feature + gsub.getUint16(feature);
    const count = gsub.getUint16(params + charCount);
    return count === 0
        ? []
        : Array.makeBy(count, (index) => {
              const at = params + character + index * uint24;
              return String.fromCodePoint(gsub.getUint16(at) * byteValues + gsub.getUint8(at + uint24 - 1));
          });
};
const substitutionOf = (lookups: readonly number[], subtables: ReadonlyMap<number, Lookup['subTables']>) => {
    const read = lookups.flatMap((index) => subtables.get(index) ?? []);
    return { coverage: new Set(read.flatMap(Struct.get('coverage'))), alternates: new Map(read.flatMap(({ coverage, alternates }) => Array.zip(coverage, alternates)).toReversed()) };
};
const rivalsOf = (substitutions: Layout['substitutions'], tags: readonly string[], tag: string) =>
    tags.filter(
        (other) =>
            other !== tag &&
            (EXCLUSIVE.some((group) => group.has(tag) && group.has(other)) || (STYLISTIC.test(tag) && STYLISTIC.test(other) && Option.exists(Option.all([Option.fromUndefinedOr(substitutions.get(tag)), Option.fromUndefinedOr(substitutions.get(other))]), ([own, rival]) => !own.coverage.isDisjointFrom(rival.coverage)))),
    );
const languageSystems = (handle: Face) => {
    const defaultLanguage = 0xff_ff;
    return LayoutTable.literals
        .flatMap((table) => handle.getTableScriptTags(table).map((script, at) => ({ table, script, at })))
        .flatMap(({ table, script, at }) =>
            [[Option.none<string>(), defaultLanguage] as const, ...handle.getScriptLanguageTags(table, at).map((language, index) => [Option.some(language), index] as const)].map(([language, index]) => ({ table, script, language, features: handle.getLanguageFeatureTags(table, at, index) })),
        );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Layout };
