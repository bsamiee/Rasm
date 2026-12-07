import { AYAH_MARK, ayahMark, type MarkKind, Mushaf } from '@quran.ws/text';
import { Digits } from '@rasm/format/digits';
import { Unmatched } from '@rasm/search/errors';
import { Array, Effect, Equivalence, Number, Option, Order, Record, Schema, Stream, Struct } from 'effect';
import { Csv } from 'effect/encoding';
import { ayahsInPart, formatSurahAyah, generatePartBlocks, getListsOfRiwaya, isValidSurah, isValidSurahAyah, partNames, type RiwayaName, type SurahAyah, surahNamesAr, surahNamesEn } from 'quran-meta';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import type { TextStyle } from '#/text/style';

// --- [TYPES] ---------------------------------------------------------------------------

type Selection = typeof Quran.Selection.Type;

// --- [MODELS] --------------------------------------------------------------------------

const headers = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>) => Schema.Struct(Struct.Record(Struct.keys(row.fields), Schema.String));
class AyahRow extends Schema.Opaque<AyahRow>()(Schema.Struct({ surah: Digits.Numeral, number: Digits.Numeral, text: Schema.String })) {}
class SurahRow extends Schema.Opaque<SurahRow>()(Schema.Struct({ number: Digits.Numeral, name: Schema.String })) {}
const Ordinal = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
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
                    const data = getListsOfRiwaya(name);
                    const missing = surahs.flatMap(({ number, ayahs }) => (isValidSurah(number, data.meta) ? ayahs.filter((ayah) => !isValidSurahAyah([number, ayah.number], data)).map((ayah) => `${number}:${ayah.number}`) : [String(number)]));
                    return Array.isReadonlyArrayEmpty(missing) || `${name} counts no ${missing.join(', ')}`;
                },
            }),
        ),
    ),
) {
    static readonly Columns = Schema.Struct({ ayahs: headers(AyahRow), surahs: headers(SurahRow) }).annotate({ description: 'CSV header of each field' });
    static readonly Selection = Schema.TaggedUnion({ Surah: { surah: Schema.String.annotate({ description: 'Surah name or number' }), ...Bounds.fields }, Part: { part: Schema.Literals([...partNames, 'hizb']).annotate({ description: 'Division the riwayah counts' }), number: Ordinal, ...Bounds.fields } });
    static readonly #rows = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>, text: string, headed: { readonly [K in keyof F]: string }) => Stream.make(text).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(row.pipe(Schema.encodeKeys(headed)))({ headers: true, ignoreEmptyLines: true })), Stream.runCollect);
    static readonly Render = Schema.Struct({
        marks: Schema.optionalKey(Schema.Union([Schema.Boolean, Schema.Literals(['waqf', 'division', 'sajdah', 'sajdah_line', 'sah', 'raised_dot'] as const satisfies readonly MarkKind[]).pipe(Schema.Array, Schema.mutable)]).annotate({ description: 'Signs printed against words, true for every kind' })),
        lines: Schema.optionalKey(Schema.Boolean.annotate({ description: 'Breaks text where printed lines break' })),
    });
    static readonly Source = Schema.TaggedUnion({
        Csv: { ayahs: Schema.String.annotate({ description: 'Ayah CSV text' }), surahs: Schema.String.annotate({ description: 'Surah CSV text' }), columns: Quran.Columns, riwayah: Quran.fields.riwayah },
        Mushaf: { json: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: '@quran.ws/text mushaf JSON, bundled Hafs when absent' })), render: Schema.optionalKey(Quran.Render) },
    });
    static readonly decode = Quran.Source.match({
        Csv: Effect.fn('Quran.decode')(function* (csv: typeof Quran.Source.cases.Csv.Type) {
            const { ayahs, surahs } = yield* Effect.all({ ayahs: Quran.#rows(AyahRow, csv.ayahs, csv.columns.ayahs), surahs: Quran.#rows(SurahRow, csv.surahs, csv.columns.surahs) });
            const ayahsBySurah = Map.groupBy(ayahs, Struct.get('surah'));
            const named = Array.dedupeWith(surahs, sameNumber);
            const numbers = named.map(Struct.get('number'));
            const orphans = Array.difference(ayahsBySurah.keys(), numbers);
            yield* Effect.when(Unmatched.of({ subject: 'surah', query: Option.some(orphans.join(', ')), candidates: numbers.map(String) }), Effect.succeed(Array.isReadonlyArrayNonEmpty(orphans)));
            return yield* Schema.decodeEffect(Quran)({
                ...Record.getSomes({ riwayah: csv.riwayah }),
                surahs: Array.sortWith(named, Struct.get('number'), Order.Number).map(({ number, name }) => ({
                    number,
                    names: titled(number, [name]),
                    ayahs: Array.dedupeAdjacentWith(Array.sortWith(Array.map(ayahsBySurah.get(number) ?? [], Struct.omit(['surah'])), Struct.get('number'), Order.Number), sameNumber),
                })),
            });
        }),
        Mushaf: Effect.fn('Quran.decode')(function* (source: typeof Quran.Source.cases.Mushaf.Type) {
            const mushaf = yield* Option.match(source.json, { onNone: () => Effect.tryPromise({ try: () => Mushaf.hafs(), catch: TypographyError.unreadable('bundled Hafs mushaf') }), onSome: (text) => Effect.try({ try: () => Mushaf.fromJson(text), catch: TypographyError.unreadable('mushaf JSON') }) });
            const [, riwayah] = yield* Unmatched.single(Record.toEntries({ bazzi: 'Bazzi', duri: 'Douri', hafs: 'Hafs', qalun: 'Qalun', qunbul: 'Qunbul', shubah: 'Shuba', susi: 'Sousi', warsh: 'Warsh' } as const satisfies Record.ReadonlyRecord<string, RiwayaName>), {
                subject: 'mushaf key',
                query: Option.some(mushaf.key),
                names: ([key]) => Array.of(key),
            });
            return yield* Schema.decodeEffect(Quran)({
                riwayah,
                surahs: mushaf.surahs.map((surah) => {
                    const basmalah = Option.map(Option.fromNullOr(surah.basmalah), (span) => span.render(source.render));
                    return { number: surah.number, names: titled(surah.number, [surah.nameAr, surah.nameEn]), ayahs: surah.ayahs.map((ayah) => ({ number: ayah.number, text: ayah.render(source.render), ...Record.getSomes({ basmalah: ayah.number === 1 ? basmalah : Option.none() }) })) };
                }),
            });
        }),
    });

    readonly #ayahs = new Map(this.surahs.map(({ number, ayahs }) => [number, new Map(ayahs.map((ayah) => [ayah.number, ayah] as const))] as const));
    select(selection: Selection) {
        return Quran.Selection.match(selection, {
            Surah: ({ surah, from, to }) =>
                Effect.flatMap(this.surah(surah), (chapter) =>
                    Option.match(this.riwayah, {
                        onNone: () => Effect.map(spanned(`ayah in surah ${chapter.number}`, { from, to }, chapter.ayahs.map(Struct.get('number'))), (range) => chapter.ayahs.filter(({ number }) => Number.between(number, range))),
                        onSome: () => counted(this, { part: 'surah', number: chapter.number, from, to }),
                    }),
                ),
            Part: (part) => counted(this, part),
        });
    }
    text<E, R>(selection: Selection, { separator, face, settings }: { readonly separator: string; readonly face: (marks: string) => Effect.Effect<Pick<Face, 'draws'>, E, R>; readonly settings: Pick<TextStyle, 'formatDigits'> }) {
        return this.select(selection).pipe(
            Effect.flatMap((ayahs) => Effect.flatMap(face(ayahs.flatMap((ayah) => ayah.forms(settings)).join('')), (drawing) => Effect.forEach(ayahs, (ayah) => ayah.marked(separator, drawing, settings)))),
            Effect.map(Array.join('')),
        );
    }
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
const titled = (number: number, names: Array.NonEmptyReadonlyArray<string>) =>
    Array.dedupe(
        Array.appendAll(
            names,
            [surahNamesAr, surahNamesEn].flatMap((table) => Option.getOrElse(Array.get(table, number), Array.empty)),
        ),
    );
const spanned = (subject: string, { from, to }: Bounds, numbers: readonly number[]) => {
    const end = Option.getOrElse(Array.last(numbers), () => 0);
    const range = { minimum: Option.getOrElse(from, () => 1), maximum: Option.getOrElse(to, () => end) };
    return range.maximum <= end && numbers.some(Number.between(range)) ? Effect.succeed(range) : Unmatched.of({ subject, query: Option.some(`${range.minimum}-${range.maximum}`), candidates: numbers.map(String) });
};
const counted = Effect.fnUntraced(function* (quran: Quran, { part, number, ...bounds }: Omit<typeof Quran.Selection.cases.Part.Type, '_tag'>) {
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
