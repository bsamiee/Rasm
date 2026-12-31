import { Array, Effect, Function, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Tuple } from 'effect';
import { Csv } from 'effect/encoding';
import { TypesettingError } from '#/errors';
import type { FontFace } from '#/font/face';

// --- [TYPES] ---------------------------------------------------------------------------

const Character = Schema.String.check(Schema.isPattern(/^(?:(?:0x|u\+)?[\da-f]{1,6}(?: |$))+$/iv)).pipe(
    Schema.decodeTo(Schema.NonEmptyString.check(Schema.makeFilter((text: string) => text.isWellFormed(), { expected: 'well-formed Unicode string' })), {
        decode: SchemaGetter.transformEffect((cell: string, options) =>
            Effect.try({
                try: () => cell.replaceAll(/(?:0x|u\+)?(?<hex>[\da-f]{1,6}) ?/giv, (_, hex: string) => Option.getOrThrow(Option.liftPredicate(String.fromCodePoint(Number.parseInt(hex, 16)), (character) => character.isWellFormed()))),
                catch: () => new SchemaIssue.InvalidValue({ expected: 'Unicode code points' }, cell, options),
            }),
        ),
        encode: SchemaGetter.transform((text: string) =>
            Array.fromIterable(text)
                .map((character) => (character.codePointAt(0) ?? 0).toString(16))
                .join(' '),
        ),
    }),
);

class CharacterSets extends Schema.Class<CharacterSets, { readonly brand: unique symbol }>('CharacterSets')({ sets: Schema.Record(Schema.String, Schema.ReadonlySet(Character)) }) {
    static readonly decode = Effect.fn('CharacterSets.decode')(function* (tsv: string) {
        const rows = yield* Stream.make(tsv).pipe(Stream.pipeThroughChannel(Csv.decodeString({ delimiter: '\t', headers: true, ignoreEmptyLines: true })), Stream.runCollect);
        return yield* Schema.decodeEffect(CharacterSets)({ sets: Record.map(Array.groupBy(rows.flatMap(Record.toEntries), Tuple.get(0)), (entries) => new Set(Array.map(entries, Tuple.get(1)).filter(Predicate.isTruthy))) });
    });

    static readonly exemplars = Effect.fn('CharacterSets.exemplars')(function* (language: string) {
        const { CaseMapper, CodePointSetData, ExemplarCharacters, GeneralCategory, GeneralCategoryGroup, IndicConjunctBreak, Locale, Script, ScriptWithExtensions } = yield* Effect.promise(() => import('@rasm/icu/icu4x'));
        const sets = yield* Effect.try({
            try: () =>
                Record.map(
                    { main: ExemplarCharacters.createMain, auxiliary: ExemplarCharacters.createAuxiliary, punctuation: ExemplarCharacters.createPunctuation, numbers: ExemplarCharacters.createNumbers, index: ExemplarCharacters.createIndex },
                    Function.apply(Locale.fromString(new Intl.Locale(language).minimize().toString())),
                ),
            catch: TypesettingError.from({ _tag: 'Unsupported' }, `language ${language}`),
        });
        const uncharacterized = [GeneralCategory.PrivateUse, GeneralCategory.Surrogate].reduce((group, category) => group.union(category.toGroup()), GeneralCategory.Unassigned.toGroup());
        const assigned = Array.fromIterable(CodePointSetData.createGeneralCategoryGroup(uncharacterized.complement()).iterRanges());
        const members = Record.map(sets, (set) =>
            assigned
                .values()
                .filter((point) => set.contains(point))
                .map((point) => String.fromCodePoint(point))
                .toArray(),
        );
        yield* Array.isReadonlyArrayEmpty(members.main) ? TypesettingError.of({ _tag: 'Unsupported' }, `exemplar characters of ${language}`) : Effect.void;
        const scripts = new ScriptWithExtensions().asBorrowed;
        const scriptOf = (text: string) => scripts.getScriptVal(text.codePointAt(0) ?? 0);
        const inherited = Script.Inherited.toIntegerValue();
        const letters = Array.union(members.main, members.auxiliary);
        const composing = new Set(letters.filter((letter) => Array.fromIterable(letter.normalize('NFD')).some((part) => scriptOf(part) === inherited)).map(scriptOf));
        const marks = Array.fromIterable(CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.mark()).iterRanges()).filter((point) => !CodePointSetData.defaultIgnorableCodePointForChar(point));
        const extending = (script: number) =>
            Function.pipe(scripts.getScriptExtensionsSet(script), (extensions) =>
                marks
                    .values()
                    .filter((mark) => extensions.contains(mark))
                    .map((mark) => String.fromCodePoint(mark))
                    .toArray(),
            );
        const attached = (set: (typeof sets)['main'], growth: { readonly marks: readonly string[]; readonly bases: readonly string[] }, clusters: readonly string[]): readonly string[] =>
            Array.match(
                clusters.flatMap((cluster) => growth.marks.flatMap((mark) => [cluster + mark, ...(IndicConjunctBreak.forChar(mark.codePointAt(0) ?? 0) === IndicConjunctBreak.Linker ? growth.bases.map((base) => cluster + mark + base) : [])])).filter((candidate) => set.containsStr(candidate)),
                { onEmpty: Array.empty, onNonEmpty: (extendedClusters) => [...extendedClusters, ...attached(set, growth, extendedClusters)] },
            );
        return CharacterSets.make({
            sets: Record.map(sets, (set, kind) =>
                Function.pipe(
                    [...members[kind], ...Array.fromIterable(Map.groupBy(Array.union(letters, members[kind]), scriptOf)).flatMap(([script, bases]) => attached(set, { marks: [...extending(script), ...(composing.has(script) ? extending(inherited) : [])], bases }, bases))],
                    (clusters) => new Set([...clusters, ...clusters.map((cluster) => String.fromCodePoint(...Array.fromIterable(cluster).map((character) => CaseMapper.simpleUppercaseWithCompiledData(character.codePointAt(0) ?? 0))))]),
                ),
            ),
        });
    });

    coverage(face: Pick<FontFace, 'covers'>) {
        const parts = Record.map(this.sets, (characters) =>
            Array.partition(
                characters,
                Result.liftPredicate((cluster: string) => face.covers(cluster), Function.identity),
            ),
        );
        return { covered: CharacterSets.make({ sets: Record.map(parts, ([covered]) => new Set(covered)) }), missing: CharacterSets.make({ sets: Record.map(parts, ([, missing]) => new Set(missing)) }) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterSets };
