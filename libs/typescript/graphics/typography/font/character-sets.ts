import { Array, Effect, Function, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Tuple } from 'effect';
import { Csv } from 'effect/encoding';
import type { CodePointRangeIterator } from 'icu';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';

// --- [MODELS] --------------------------------------------------------------------------

const Character = Schema.String.check(Schema.isPattern(/^(?:(?:U\+|0x)?[\dA-F]{1,6}(?: |$))+$/iu)).pipe(
    Schema.decodeTo(Schema.NonEmptyString.check(Schema.makeFilter((text: string) => text.isWellFormed(), { expected: 'a well-formed Unicode string' })), {
        decode: SchemaGetter.transformEffect((cell: string, options) => Effect.try({ try: () => String.fromCodePoint(...Array.fromIterable(cell.matchAll(/[\dA-F]+(?= |$)/giu)).map(([hex]) => Number.parseInt(hex, 16))), catch: () => new SchemaIssue.InvalidValue({ expected: 'Unicode code points' }, cell, options) })),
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
        const { CaseMapper, CodePointSetData, ExemplarCharacters, GeneralCategoryGroup, IndicConjunctBreak, Locale, Script, ScriptWithExtensions } = yield* Effect.promise(() => import('icu'));
        const sets = yield* Effect.try({
            try: () =>
                Record.map(
                    { main: ExemplarCharacters.createMain, auxiliary: ExemplarCharacters.createAuxiliary, punctuation: ExemplarCharacters.createPunctuation, numbers: ExemplarCharacters.createNumbers, index: ExemplarCharacters.createIndex },
                    Function.apply(Locale.fromString(new Intl.Locale(language).minimize().toString())),
                ),
            catch: TypographyError.unsupported(`language ${language}`),
        });
        const codespace = codePoints(CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.all()).iterRanges());
        const members = Record.map(sets, (set) => codespace.filter((point) => set.contains(point)).map((point) => String.fromCodePoint(point)));
        yield* Effect.when(TypographyError.unsupported(`exemplar characters of ${language}`)(), Effect.succeed(Array.isReadonlyArrayEmpty(members.main)));
        const scripts = new ScriptWithExtensions().asBorrowed;
        const scriptOf = (text: string) => scripts.getScriptVal(text.codePointAt(0) ?? 0);
        const inherited = Script.Inherited.toIntegerValue();
        const letters = Array.union(members.main, members.auxiliary);
        const composing = new Set(letters.filter((letter) => Array.fromIterable(letter.normalize('NFD')).some((part) => scriptOf(part) === inherited)).map(scriptOf));
        const marks = codePoints(CodePointSetData.createGeneralCategoryGroup(GeneralCategoryGroup.mark()).iterRanges()).filter((point) => !CodePointSetData.defaultIgnorableCodePointForChar(point));
        const extending = (script: number) => Function.pipe(scripts.getScriptExtensionsSet(script), (extensions) => marks.filter((mark) => extensions.contains(mark)).map((mark) => String.fromCodePoint(mark)));
        const attached = (set: (typeof sets)['main'], growth: { readonly marks: readonly string[]; readonly bases: readonly string[] }, clusters: readonly string[]): readonly string[] =>
            Array.match(
                clusters.flatMap((cluster) => growth.marks.flatMap((mark) => [cluster + mark, ...(IndicConjunctBreak.forChar(mark.codePointAt(0) ?? 0) === IndicConjunctBreak.Linker ? growth.bases.map((base) => cluster + mark + base) : [])])).filter((candidate) => set.containsStr(candidate)),
                { onEmpty: Array.empty, onNonEmpty: (found) => [...found, ...attached(set, growth, found)] },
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

    coverage(face: Pick<Face, 'covers'>) {
        const parts = Record.map(this.sets, (characters) =>
            Array.partition(
                characters,
                Result.liftPredicate((cluster: string) => face.covers(cluster), Function.identity),
            ),
        );
        return { covered: CharacterSets.make({ sets: Record.map(parts, ([covered]) => new Set(covered)) }), missing: CharacterSets.make({ sets: Record.map(parts, ([, missing]) => new Set(missing)) }) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const codePoints = (ranges: CodePointRangeIterator): readonly number[] =>
    Array.unfold(ranges, (iterator) =>
        Option.map(
            Option.liftPredicate(iterator.next(), ({ done }) => !done),
            ({ start, end }) => [Array.range(start, end), iterator] as const,
        ),
    ).flat();

// --- [EXPORTS] -------------------------------------------------------------------------

export { CharacterSets };
