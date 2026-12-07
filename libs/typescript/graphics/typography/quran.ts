import { AYAH_MARK, ayahMark, type MarkKind, Mushaf } from '@quran.ws/text';
import { Digits } from '@rasm/format/digits';
import { Unmatched } from '@rasm/search/errors';
import { Array, Effect, Equivalence, FileSystem, Number, Option, Order, Record, Schema, Stream, Struct } from 'effect';
import { Csv } from 'effect/encoding';
import { ayahsInPart, formatSurahAyah, generatePartBlocks, getListsOfRiwaya, isValidSurah, isValidSurahAyah, partNames, type RiwayaData, type RiwayaName, type SurahAyah, type SurahNames, surahNamesAr, surahNamesEn } from 'quran-meta';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import type { TextStyle } from '#/text/style';

// --- [TYPES] ---------------------------------------------------------------------------

type Selection = typeof Quran.Selection.Type;
type Part = Extract<Selection, { readonly _tag: 'Part' }>['part'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const PARTS = [...partNames, 'hizb'] as const;
const NAMES: readonly SurahNames[] = [surahNamesAr, surahNamesEn];

// --- [MODELS] --------------------------------------------------------------------------

const headers = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>) => Schema.Struct(Struct.Record(Struct.keys(row.fields), Schema.String));
class AyahRow extends Schema.Opaque<AyahRow>()(Schema.Struct({ surah: Digits.Numeral, number: Digits.Numeral, text: Schema.String })) {}
class SurahRow extends Schema.Opaque<SurahRow>()(Schema.Struct({ number: Digits.Numeral, name: Schema.String })) {}
const Ordinal = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const AbsolutePath = Schema.String.check(Schema.isStartingWith('/'));
const Riwayah = Schema.Literals(['Bazzi', 'Douri', 'Hafs', 'Qalun', 'Qunbul', 'Shuba', 'Sousi', 'Warsh'] as const satisfies readonly RiwayaName[]).annotate({ description: 'Riwayah counting surah and ayah numbers and divisions' });
class Bounds extends Schema.Opaque<Bounds>()(Schema.Struct({ from: Schema.OptionFromOptionalKey(Ordinal.annotate({ description: 'First ayah, counted within the surah or division' })), to: Schema.OptionFromOptionalKey(Ordinal.annotate({ description: 'Last ayah, counted within the surah or division' })) })) {}
class Ayah extends Schema.Class<Ayah, { readonly brand: unique symbol }>('Ayah')({ number: Schema.Int, text: Schema.String, basmalah: Schema.OptionFromOptionalKey(Schema.String) }) {
    forms(settings: Pick<TextStyle, 'formatDigits'>) {
        const mark = settings.formatDigits(ayahMark(this.number)).text;
        return [mark, `\u{FD3F}${mark.slice(AYAH_MARK.length)}\u{FD3E}`] as const;
    }
    marked(separator: string, face: Pick<Face, 'draws'>, settings: Pick<TextStyle, 'formatDigits'>): Effect.Effect<string, Unmatched> {
        const forms = this.forms(settings);
        return Effect.fromOption(
            Array.findFirst(forms, (form) => face.draws(form)),
            () => Unmatched.of({ subject: 'ayah mark the face draws', query: Option.some(String(this.number)), candidates: forms }),
        ).pipe(Effect.map((form) => [...Option.toArray(this.basmalah), `${this.text}\u{A0}${form}`].map((line) => `${line}${separator}`).join('')));
    }
}
class Surah extends Schema.Class<Surah, { readonly brand: unique symbol }>('Surah')({ number: Schema.Int, names: Schema.NonEmptyArray(Schema.String), ayahs: Schema.Array(Ayah) }) {}
class Quran extends Schema.Class<Quran, { readonly brand: unique symbol }>('Quran')(
    Schema.Struct({ riwayah: Schema.OptionFromOptionalKey(Riwayah), surahs: Schema.Array(Surah) }).check(
        Schema.makeFilter(({ riwayah, surahs }) =>
            Option.match(riwayah, {
                onNone: () => true,
                onSome: (name) => {
                    const missing = surahs.flatMap(uncounted(getListsOfRiwaya(name)));
                    return Array.isReadonlyArrayEmpty(missing) || `${name} counts no ${missing.join(', ')}`;
                },
            }),
        ),
    ),
) {
    static readonly Columns = Schema.Struct({ ayahs: headers(AyahRow), surahs: headers(SurahRow) }).annotate({ description: 'CSV header of each field' });
    static readonly Selection = Schema.TaggedUnion({ Surah: { surah: Schema.String.annotate({ description: 'Surah name or number' }), ...Bounds.fields }, Part: { part: Schema.Literals(PARTS).annotate({ description: 'Division the riwayah counts' }), number: Ordinal, ...Bounds.fields } });
    static readonly #rows = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>, text: string, headed: { readonly [K in keyof F]: string }) => Stream.make(text).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(row.pipe(Schema.encodeKeys(headed)))({ headers: true, ignoreEmptyLines: true })), Stream.runCollect);
    static readonly decode = Effect.fn('Quran.decode')(function* (
        csv: { readonly ayahs: string; readonly surahs: string },
        columns: { readonly ayahs: Record.ReadonlyRecord<keyof AyahRow, string>; readonly surahs: Record.ReadonlyRecord<keyof SurahRow, string> },
        riwayah: Quran['riwayah'] = Option.none(),
        tables: readonly SurahNames[] = NAMES,
    ) {
        const [ayahs, surahs] = yield* Effect.all([Quran.#rows(AyahRow, csv.ayahs, columns.ayahs), Quran.#rows(SurahRow, csv.surahs, columns.surahs)]);
        const ayahsBySurah = Map.groupBy(ayahs, Struct.get('surah'));
        const named = Array.dedupeWith(surahs, sameNumber);
        const numbers = named.map(Struct.get('number'));
        yield* Array.match(Array.difference(ayahsBySurah.keys(), numbers), { onEmpty: () => Effect.void, onNonEmpty: (keys) => Unmatched.of({ subject: 'surah', query: Option.some(keys.join(', ')), candidates: numbers.map(String) }) });
        return yield* Schema.decodeEffect(Quran)({
            ...Record.getSomes({ riwayah }),
            surahs: Array.sortWith(named, Struct.get('number'), Order.Number).map(({ number, name }) => ({
                number,
                names: titled(number, [name], tables),
                ayahs: Array.dedupeAdjacentWith(Array.sortWith(Array.map(ayahsBySurah.get(number) ?? [], Struct.omit(['surah'])), Struct.get('number'), Order.Number), sameNumber),
            })),
        });
    });
    static readonly Render = Schema.Struct({
        marks: Schema.optionalKey(Schema.Union([Schema.Boolean, Schema.Literals(['waqf', 'division', 'sajdah', 'sajdah_line', 'sah', 'raised_dot'] as const satisfies readonly MarkKind[]).pipe(Schema.Array, Schema.mutable)]).annotate({ description: 'Signs printed against words, true for every kind' })),
        lines: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Breaks text where printed lines break' })),
    });
    static readonly Source = Schema.TaggedUnion({
        Csv: { ayahs: AbsolutePath.annotate({ description: 'Ayah CSV path' }), surahs: AbsolutePath.annotate({ description: 'Surah CSV path' }), columns: Quran.Columns, riwayah: Quran.fields.riwayah },
        Mushaf: { file: Schema.OptionFromOptionalKey(AbsolutePath.annotate({ description: '@quran.ws/text mushaf JSON path, bundled Hafs when absent' })), render: Schema.optionalKey(Quran.Render) },
    });
    static readonly mushaf = Effect.fn('Quran.mushaf')(function* (json: Option.Option<string> = Option.none(), render: Parameters<Mushaf['surahs'][number]['ayahs'][number]['render']>[0] = {}, tables: readonly SurahNames[] = NAMES) {
        const mushaf = yield* Option.match(json, { onNone: () => Effect.tryPromise({ try: () => Mushaf.hafs(), catch: TypographyError.unreadable('bundled Hafs mushaf') }), onSome: (text) => Effect.try({ try: () => Mushaf.fromJson(text), catch: TypographyError.unreadable('mushaf JSON') }) });
        const keys = { bazzi: 'Bazzi', duri: 'Douri', hafs: 'Hafs', qalun: 'Qalun', qunbul: 'Qunbul', shubah: 'Shuba', susi: 'Sousi', warsh: 'Warsh' } as const satisfies Record.ReadonlyRecord<string, RiwayaName>;
        const [, riwayah] = yield* Unmatched.single(Record.toEntries(keys), { subject: 'mushaf key', query: Option.some(mushaf.key), names: ([key]) => Array.of(key) });
        return yield* Schema.decodeEffect(Quran)({
            riwayah,
            surahs: mushaf.surahs.map((surah) => {
                const basmalah = Option.map(Option.fromNullOr(surah.basmalah), (span) => span.render(render));
                return { number: surah.number, names: titled(surah.number, [surah.nameAr, surah.nameEn], tables), ayahs: surah.ayahs.map((ayah) => ({ number: ayah.number, text: ayah.render(render), ...Record.getSomes({ basmalah: ayah.number === 1 ? basmalah : Option.none() }) })) };
            }),
        });
    });
    static readonly read = Effect.fn('Quran.read')(function* (source: typeof Quran.Source.Type, tables: readonly SurahNames[] = NAMES) {
        const files = yield* FileSystem.FileSystem;
        return yield* Quran.Source.match(source, {
            Csv: ({ ayahs, surahs, columns, riwayah }) => Effect.flatMap(Effect.all({ ayahs: files.readFileString(ayahs), surahs: files.readFileString(surahs) }), (csv) => Quran.decode(csv, columns, riwayah, tables)),
            Mushaf: ({ file, render }) => Effect.flatMap(file.pipe(Option.map(files.readFileString), Effect.transposeOption), (json) => Quran.mushaf(json, render, tables)),
        });
    });
    static readonly select = (quran: Quran) =>
        Quran.Selection.match({ Surah: ({ surah, from, to }) => Effect.flatMap(quran.surah(surah), (chapter) => (Option.isNone(quran.riwayah) ? within(chapter, { from, to }) : counted(quran, 'surah', chapter.number, { from, to }))), Part: ({ part, number, from, to }) => counted(quran, part, number, { from, to }) });
    static readonly text = <E, R>(quran: Quran, separator: string, face: (marks: string) => Effect.Effect<Pick<Face, 'draws'>, E, R>, settings: Pick<TextStyle, 'formatDigits'>) =>
        Effect.fnUntraced(function* (selection: Selection) {
            const ayahs = yield* Quran.select(quran)(selection);
            const drawing = yield* face(ayahs.flatMap((ayah) => ayah.forms(settings)).join(''));
            return (yield* Effect.forEach(ayahs, (ayah) => ayah.marked(separator, drawing, settings))).join('');
        });

    readonly #ayahs = new Map(this.surahs.map(({ number, ayahs }) => [number, new Map(ayahs.map((ayah) => [ayah.number, ayah] as const))] as const));
    surah(query: string) {
        return Unmatched.single(this.surahs, { subject: 'surah', query: Option.some(query), names: ({ names, number }) => Array.append(names, String(number)) });
    }
    ayah(reference: SurahAyah): Effect.Effect<Ayah, Unmatched> {
        const [surah, number] = reference;
        return Effect.fromOption(Option.fromUndefinedOr(this.#ayahs.get(surah)).pipe(Option.flatMapNullishOr((ayahs) => ayahs.get(number))), () => Unmatched.of({ subject: 'ayah text', query: Option.some(formatSurahAyah(reference)) }));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameNumber: Equivalence.Equivalence<{ readonly number: number }> = Equivalence.mapInput(Equivalence.Number, Struct.get('number'));
const titled = (number: number, names: Array.NonEmptyReadonlyArray<string>, tables: readonly SurahNames[]) =>
    Array.dedupe(
        Array.appendAll(
            names,
            tables.flatMap((table) => Option.getOrElse(Array.get(table, number), Array.empty)),
        ),
    );
const uncounted =
    (data: RiwayaData) =>
    ({ number, ayahs }: Surah): readonly string[] =>
        isValidSurah(number, data.meta) ? ayahs.filter((ayah) => !isValidSurahAyah([number, ayah.number], data)).map((ayah) => `${number}:${ayah.number}`) : [String(number)];
const spanned = (subject: string, { from, to }: Bounds, numbers: readonly number[]) => {
    const end = Option.getOrElse(Array.last(numbers), () => 0);
    const range = { minimum: Option.getOrElse(from, () => 1), maximum: Option.getOrElse(to, () => end) };
    return range.maximum <= end && numbers.some(Number.between(range)) ? Effect.succeed(range) : Unmatched.of({ subject, query: Option.some(`${range.minimum}-${range.maximum}`), candidates: numbers.map(String) });
};
const within = (surah: Surah, bounds: Bounds) => Effect.map(spanned(`ayah in surah ${surah.number}`, bounds, surah.ayahs.map(Struct.get('number'))), (range) => surah.ayahs.filter(({ number }) => Number.between(number, range)));
const counted = Effect.fnUntraced(function* (quran: Quran, part: Part, number: number, bounds: Bounds) {
    const data = getListsOfRiwaya(yield* Effect.fromOption(quran.riwayah, () => Unmatched.of({ subject: `riwayah counting ${part}`, candidates: Riwayah.literals })));
    const quarters = data.meta.numRubAlHizbs / data.meta.numHizbs;
    const references = yield* Effect.try({
        try: () => (part === 'hizb' ? Array.range((number - 1) * quarters + 1, number * quarters).flatMap((quarter) => Array.fromIterable(ayahsInPart('rubAlHizb', quarter, data))) : Array.fromIterable(ayahsInPart(part, number, data))),
        catch: () => Unmatched.of({ subject: `${part} in ${data.meta.riwayaName}`, query: Option.some(String(number)), candidates: (part === 'hizb' ? Array.range(1, data.meta.numHizbs) : (generatePartBlocks(part, data) ?? []).map((_, index) => index + 1)).map(String) }),
    });
    const { minimum, maximum } = yield* spanned(`ayah in ${part} ${number}`, bounds, Array.range(1, references.length));
    return yield* Effect.validate(references.slice(minimum - 1, maximum), (reference) => quran.ayah(reference)).pipe(Effect.mapError((missing) => Unmatched.of({ subject: 'ayah text', query: Option.some(Array.getSomes(missing.map(Struct.get('query'))).join(', ')) })));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Quran };
