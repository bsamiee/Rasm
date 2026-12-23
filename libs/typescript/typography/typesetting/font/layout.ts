import { Array, Function, Number, Option, Record, Result, Schema, SchemaGetter, Struct } from 'effect';
import { Feature, type FeatureNameIds, otTagsFromScriptAndLanguage } from 'harfbuzzjs';
import { Direction } from 'harfbuzzjs/engine/buffer';
import { Face } from 'harfbuzzjs/face';
import type { Font } from 'harfbuzzjs/font';
import type { Names } from '#/font/names';
import type { Tables } from '#/font/tables';
import type { ShapedText } from '#/shaping/shaped-text';

// --- [VALUES] --------------------------------------------------------------------------

const CHOOSABLE = /^(?:aalt|salt|cv\d{2})$/v;
const STYLISTIC = /^ss\d{2}$/v;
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
const SIDES = { left: { feature: 'lfbd', direction: Direction.LTR }, right: { feature: 'rtbd', direction: Direction.RTL } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Omitted = Schema.optionalKey(Schema.Never);
const omitMetadata = <S extends Schema.Top>(schema: S) => Omitted.pipe(Schema.decodeTo(schema, { decode: SchemaGetter.forbidden(() => 'Encoded layout omits its face and substitutions'), encode: SchemaGetter.omit() }));
const LayoutTable = Schema.Literals(['GSUB', 'GPOS']);
const Substitution = Schema.Struct({ coverage: Schema.ReadonlySet(Schema.Int), alternates: Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.Int)) });
const Bounds = Schema.TaggedUnion({ Lookups: { indexes: Schema.NonEmptyArray(Schema.Int) }, Distances: { adjustments: Schema.ReadonlyMap(Schema.Int, Schema.Int) } });
class Layout extends Schema.Class<Layout, { readonly brand: unique symbol }>('Layout')({
    features: Schema.Array(Schema.Struct({ tag: Schema.String, ...Record.map(LABELS, () => Schema.OptionFromOptionalKey(Schema.String)), ...Struct.Record(['parameters', 'characters', 'rivals'], Schema.Array(Schema.String)) })),
    languageSystems: Schema.Array(Schema.Struct({ table: LayoutTable, script: Schema.String, language: Schema.OptionFromOptionalKey(Schema.String), features: Schema.Array(Schema.String) })),
    substitutions: omitMetadata(Schema.ReadonlyMap(Schema.String, Substitution)),
    bounds: Schema.Struct(Record.map(SIDES, () => Schema.OptionFromOptionalKey(Bounds))),
    carets: Schema.ReadonlyMap(Schema.Int, Schema.Array(Schema.Int)),
    handle: omitMetadata(Schema.instanceOf(Face)),
}) {
    static readonly justificationAlternates = 'jalt';
    static readonly of = (handle: Face, names: Names, tables: Pick<Tables, 'opticalBounds' | 'carets'>) => {
        const records = LayoutTable.literals.flatMap((table) => handle.getTableFeatureTags(table).map((tag, at) => ({ table, tag, at, lookups: handle.getFeatureLookups(table, at), ids: Option.fromUndefinedOr(handle.getFeatureNameIds(table, at)) })));
        const settings = handle.aatFeatures().flatMap((feature) => feature.selectors.flatMap((selector) => selector.featureTags.map((tag) => ({ tag, feature, selector }))));
        const exclusive = settings.filter(({ feature }) => feature.defaultIndex !== undefined);
        const opposed = Record.map(
            Array.groupBy(
                Map.groupBy(exclusive, ({ feature }) => feature.type)
                    .values()
                    .flatMap((group) => Array.cartesian(group, group).filter(([own, rival]) => own.selector.enable !== rival.selector.enable)),
                ([own]) => own.tag,
            ),
            Array.map(([, rival]) => rival.tag),
        );
        const substituting = records.filter(({ table, tag }) => table === 'GSUB' && (tag === Layout.justificationAlternates || CHOOSABLE.test(tag) || STYLISTIC.test(tag)));
        const substitutions = new Map(
            Record.collect(Array.groupBy(substituting, Struct.get('tag')), (tag, rows) => {
                const lookups = Array.dedupe(rows.flatMap(Struct.get('lookups')));
                const [{ table }] = rows;
                const coverage = new Set(lookups.values().flatMap((lookup) => handle.lookupGlyphs(table, lookup).input));
                return [
                    tag,
                    {
                        coverage,
                        alternates: new Map(
                            coverage.values().flatMap((glyph) =>
                                Array.findFirst(lookups, (lookup) => Option.liftPredicate([...handle.glyphAlternates(lookup, glyph)], Array.isArrayNonEmpty)).pipe(
                                    Option.map((alternates) => [glyph, alternates] as const),
                                    Option.toArray,
                                ),
                            ),
                        ),
                    },
                ] as const;
            }),
        );
        const unlabeled = { ...Record.map(LABELS, () => Option.none<string>()), parameters: Array.empty<string>(), characters: Array.empty<string>() };
        const grouped = Array.groupBy(
            [
                ...records.map(({ table, tag, at, ids }) => ({
                    tag,
                    labels: Option.map(ids, (named) => ({
                        ...Record.map(LABELS, (key) => names.findById(named[key])),
                        parameters: Array.filterMap(named.paramUiLabelNameIds, (id) => Result.fromOption(names.findById(id), Function.constVoid)),
                        characters: Array.fromIterable(handle.featureCharacters(table, at)).map((point) => String.fromCodePoint(point)),
                    })),
                })),
                ...settings.map(({ tag }) => ({ tag, labels: Option.none() })),
            ],
            Struct.get('tag'),
        );
        return Layout.make({
            features: Record.collect(grouped, (tag, rows) => ({
                tag,
                ...Option.getOrElse(Option.firstSomeOf(rows.map(Struct.get('labels'))), Function.constant(unlabeled)),
                rivals: Record.keys(grouped).filter(
                    (other) =>
                        other !== tag &&
                        ((RIVALS.get(tag)?.has(other) ?? false) ||
                            Option.exists(Record.get(opposed, tag), Array.contains(other)) ||
                            (STYLISTIC.test(tag) && STYLISTIC.test(other) && Option.exists(Option.all([Option.fromUndefinedOr(substitutions.get(tag)), Option.fromUndefinedOr(substitutions.get(other))]), ([own, rival]) => !own.coverage.isDisjointFrom(rival.coverage)))),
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
                    Option.liftPredicate(tables.opticalBounds[side], (adjustments) => adjustments.size > 0).pipe(Option.map((adjustments) => Bounds.cases.Distances.make({ adjustments }))),
                ]),
            ),
            carets: tables.carets,
            handle,
        });
    };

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
    supports(tag: string, script: string) {
        return Array.match(
            this.languageSystems.filter((system) => system.table === 'GSUB' && Option.isNone(system.language)),
            {
                onEmpty: () => this.features.some((feature) => feature.tag === tag),
                onNonEmpty: (systems) =>
                    Option.fromUndefinedOr(this.handle.selectTableScript(Array.headNonEmpty(systems).table, otTagsFromScriptAndLanguage(script, '').scriptTags)).pipe(
                        Option.flatMap((selected) => Array.findFirst(systems, (system) => system.script === selected.tag)),
                        Option.exists((system) => system.features.includes(tag)),
                    ),
            },
        );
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
    ligatureCarets(font: Font, glyph: number) {
        return Option.liftPredicate(font.getLigatureCarets(Direction.LTR, glyph), Array.isArrayNonEmpty).pipe(
            Option.getOrElse(() => this.carets.get(glyph) ?? []),
            Array.map((units) => units / font.face.upem),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Layout };
