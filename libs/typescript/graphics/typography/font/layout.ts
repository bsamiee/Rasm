import { Array, Effect, Function, Option, Record, Schema, SchemaGetter, Struct } from 'effect';
import { Feature, type FeatureNameIds } from 'harfbuzzjs';
import { TypographyError } from '#/errors';
import type { Member } from '#/font/member';
import { Tables } from '#/font/tables';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [CHOOSABLE, STYLISTIC, VARIANT] = [/^(?:aalt|salt|cv\d{2})$/u, /^ss\d{2}$/u, /^cv\d{2}$/u] as const;
const EXCLUSIVE: readonly ReadonlySet<string>[] = [new Set(['lnum', 'onum']), new Set(['pnum', 'tnum'])];
const LABELS = { name: 'uiLabelNameId', tooltip: 'uiTooltipTextNameId', sample: 'sampleTextNameId' } as const satisfies Record.ReadonlyRecord<string, keyof FeatureNameIds>;

// --- [MODELS] --------------------------------------------------------------------------

const LayoutTable = Schema.Literals(['GSUB', 'GPOS']);
const Substitution = Schema.Struct({ coverage: Schema.ReadonlySet(Schema.Int), alternates: Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.Int)) });
class Layout extends Schema.Class<Layout, { readonly brand: unique symbol }>('Layout')({
    features: Schema.Array(Schema.Struct({ tag: Schema.String, ...Record.map(LABELS, () => Schema.OptionFromOptionalKey(Schema.String)), ...Struct.Record(['parameters', 'characters', 'rivals'], Schema.Array(Schema.String)) })),
    languageSystems: Schema.Array(Schema.Struct({ table: LayoutTable, script: Schema.String, language: Schema.OptionFromOptionalKey(Schema.String), features: Schema.Array(Schema.String) })),
    substitutions: Schema.ReadonlyMap(Schema.String, Substitution).pipe(Schema.encodeTo(Schema.optionalKey(Schema.Never), { decode: SchemaGetter.forbidden(() => 'Encoded layout omits substitutions'), encode: SchemaGetter.omit() })),
}) {
    static readonly justificationAlternates = 'jalt';
    static readonly Choice = Schema.Struct({ cluster: Schema.Int, glyph: Schema.Int, feature: Schema.String });
    static readonly of = Effect.fn('Layout.of')(function* ({ handle, names }: Pick<Member, 'handle' | 'names'>, tables: Tables) {
        const records = yield* Effect.try({
            try: () => {
                const { buffer } = tables.stream;
                const gsub = Record.get(tables.directory.tables, 'GSUB').pipe(
                    Option.filter(({ length }) => length > 0),
                    Option.map(({ offset, length }) => new DataView(buffer.buffer, buffer.byteOffset + offset, length)),
                );
                return LayoutTable.literals
                    .flatMap((table) => handle.getTableFeatureTags(table).map((tag, at) => ({ table, tag, at })))
                    .map(({ table, tag, at }) => ({
                        table,
                        tag,
                        lookups: handle.getFeatureLookups(table, at),
                        labels: Option.map(Option.fromUndefinedOr(handle.getFeatureNameIds(table, at)), (ids) => ({
                            ...Record.map(LABELS, (key) => names.findById(ids[key])),
                            parameters: Array.getSomes(ids.paramUiLabelNameIds.map((id) => names.findById(id))),
                            characters:
                                table === 'GSUB' && VARIANT.test(tag)
                                    ? Option.match(gsub, {
                                          onNone: Array.empty<string>,
                                          onSome: (view): readonly string[] => {
                                              const list = view.getUint16(6);
                                              const feature = list + view.getUint16(list + 2 + at * 6 + 4);
                                              const params = feature + view.getUint16(feature);
                                              const count = view.getUint16(params + 12);
                                              return count === 0 ? [] : Array.makeBy(count, (index) => String.fromCodePoint(view.getUint16(params + 14 + index * 3) * 0x1_00 + view.getUint8(params + 16 + index * 3)));
                                          },
                                      })
                                    : [],
                        })),
                    }));
            },
            catch: TypographyError.unreadable('GSUB FeatureParams'),
        });
        const substituting = records.filter(({ table, tag }) => table === 'GSUB' && (tag === Layout.justificationAlternates || CHOOSABLE.test(tag) || STYLISTIC.test(tag)));
        const subtables = yield* Tables.decodeLookups(tables, Array.dedupe(substituting.flatMap(Struct.get('lookups'))));
        const substitutions = new Map(
            Record.collect(Array.groupBy(substituting, Struct.get('tag')), (tag, rows) => {
                const read = rows.flatMap(Struct.get('lookups')).flatMap((index) => subtables.get(index) ?? []);
                return [tag, { coverage: new Set(read.flatMap(Struct.get('coverage'))), alternates: new Map(read.flatMap(({ coverage, alternates }) => Array.zip(coverage, alternates)).toReversed()) }] as const;
            }),
        );
        const unlabeled = { ...Record.map(LABELS, () => Option.none<string>()), parameters: Array.empty<string>(), characters: Array.empty<string>() };
        const grouped = Array.groupBy([...records, ...tables.availableFeatures.map((tag) => ({ tag, labels: Option.none() }))], Struct.get('tag'));
        return Layout.make({
            features: Record.collect(grouped, (tag, rows) => ({
                tag,
                ...Option.getOrElse(Option.firstSomeOf(rows.map(Struct.get('labels'))), Function.constant(unlabeled)),
                rivals: Record.keys(grouped).filter(
                    (other) =>
                        other !== tag &&
                        (EXCLUSIVE.some((group) => group.has(tag) && group.has(other)) ||
                            (STYLISTIC.test(tag) && STYLISTIC.test(other) && Option.exists(Option.all([Option.fromUndefinedOr(substitutions.get(tag)), Option.fromUndefinedOr(substitutions.get(other))]), ([own, rival]) => !own.coverage.isDisjointFrom(rival.coverage)))),
                ),
            })),
            languageSystems: LayoutTable.literals
                .flatMap((table) => handle.getTableScriptTags(table).map((script, at) => ({ table, script, at })))
                .flatMap(({ table, script, at }) =>
                    [[Option.none<string>(), 0xff_ff] as const, ...handle.getScriptLanguageTags(table, at).map((language, index) => [Option.some(language), index] as const)].map(([language, index]) => ({ table, script, language, features: handle.getLanguageFeatureTags(table, at, index) })),
                ),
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
        const unsets = Record.toEntries(features).flatMap(([tag, value]) => (value !== null && value > 0 ? Option.getOrElse(Record.get(rivals, tag), Array.empty<string>).map((rival) => [rival, null] as const) : []));
        return { ...Record.fromEntries(unsets), ...features };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Layout };
