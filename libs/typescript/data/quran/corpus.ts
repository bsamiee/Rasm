import { AYAH_MARK, ayahMark, type MarkKind, Mushaf } from '@quran.ws/text';
import { Digits } from '@rasm/format/digits';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Equivalence, Function, Number, Option, Order, Record, Result, Schema, Stream, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Csv } from 'effect/encoding';
import { ayahsInPart, formatSurahAyah, generatePartBlocks, getListsOfRiwaya, isValidSurah, isValidSurahAyah, partNames, type RiwayaName, type SurahAyah, surahNamesAr, surahNamesEn } from 'quran-meta';
import { QuranError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Selection = typeof Corpus.Selection.Type;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SEPARATOR = { field: '\u{0}', record: '\u{1}', line: '\u{20}' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const headers = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>) => Schema.Struct(Struct.Record(Struct.keys(row.fields), Schema.String));
class AyahRow extends Schema.Opaque<AyahRow>()(Schema.Struct({ surah: Digits.Numeral, number: Digits.Numeral, text: Schema.String })) {}
class SurahRow extends Schema.Opaque<SurahRow>()(Schema.Struct({ number: Digits.Numeral, name: Schema.String })) {}
const Ordinal = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const Riwayah = Schema.Literals(['Bazzi', 'Douri', 'Hafs', 'Qalun', 'Qunbul', 'Shuba', 'Sousi', 'Warsh'] as const satisfies readonly RiwayaName[]);
class Bounds extends Schema.Opaque<Bounds>()(Schema.Struct({ from: Schema.OptionFromOptionalKey(Ordinal), to: Schema.OptionFromOptionalKey(Ordinal) })) {}
class Annotations extends Schema.Opaque<Annotations>()(
    Schema.Struct({
        edition: Schema.Struct({ sha256: Schema.String }),
        ruleIds: Schema.Array(Schema.String),
        spans: Schema.Record(Schema.String, Schema.Array(Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]))),
    }),
) {}
class Ayah extends Schema.Class<Ayah, { readonly brand: unique symbol }>('Ayah')({ number: Schema.Int, text: Schema.String, basmalah: Schema.OptionFromOptionalKey(Schema.String) }) {
    marks(digits: Option.Option<Digits>) {
        const mark = Option.match(digits, { onNone: () => ayahMark(this.number), onSome: (system) => system.format(ayahMark(this.number)) });
        return [mark, `\u{FD3F}${mark.slice(AYAH_MARK.length)}\u{FD3E}`] as const;
    }

    marked(separator: string, covered: (text: string) => boolean, digits: Option.Option<Digits>): Effect.Effect<string, SearchError> {
        const marks = this.marks(digits);
        return Effect.fromOption(Array.findFirst(marks, covered), () => SearchError.of({ subject: 'ayah mark covered by face', query: Option.some(String(this.number)), candidates: marks })).pipe(
            Effect.map((mark) => [...Option.toArray(this.basmalah), `${this.text}\u{A0}${mark}`].map((line) => `${line}${separator}`).join('')),
        );
    }
}
class Surah extends Schema.Class<Surah, { readonly brand: unique symbol }>('Surah')({ number: Schema.Int, names: Schema.NonEmptyArray(Schema.String), ayahs: Schema.Array(Ayah) }) {}
const decodeAnnotations = Schema.decodeUnknownEffect(Annotations);

class Corpus extends Schema.Class<Corpus, { readonly brand: unique symbol }>('Corpus')(
    Schema.Struct({
        riwayah: Schema.OptionFromOptionalKey(Riwayah),
        surahs: Schema.Array(Surah),
        pages: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array),
    }).check(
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
    // --- [SCHEMAS]

    static readonly Columns = Schema.Struct({ ayahs: headers(AyahRow), surahs: headers(SurahRow) });
    static readonly Selection = Schema.TaggedUnion({ Surah: { surah: Schema.String, ...Bounds.fields }, Part: { part: Schema.Literals([...partNames, 'hizb']), number: Ordinal, ...Bounds.fields } });
    static readonly Render = Schema.Struct({
        marks: Schema.optionalKey(Schema.Union([Schema.Boolean, Schema.Literals(['waqf', 'division', 'sajdah', 'sajdah_line', 'sah', 'raised_dot'] as const satisfies readonly MarkKind[]).pipe(Schema.Array, Schema.mutable)])),
        lines: Schema.optionalKey(Schema.Boolean),
    });
    static readonly Source = Schema.TaggedUnion({
        Csv: { ayahs: Schema.String, surahs: Schema.String, columns: Corpus.Columns, riwayah: Corpus.fields.riwayah },
        Mushaf: { json: Schema.OptionFromOptionalKey(Schema.String), render: Schema.optionalKey(Corpus.Render) },
    });

    // --- [DECODING]

    static readonly #rows = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>, text: string, headed: { readonly [K in keyof F]: string }) => Stream.make(text).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(row.pipe(Schema.encodeKeys(headed)))({ headers: true, ignoreEmptyLines: true })), Stream.runCollect);
    static readonly decode = Corpus.Source.match({
        Csv: Effect.fn('Corpus.decode')(function* (csv) {
            const { ayahs, surahs } = yield* Effect.all({ ayahs: Corpus.#rows(AyahRow, csv.ayahs, csv.columns.ayahs), surahs: Corpus.#rows(SurahRow, csv.surahs, csv.columns.surahs) });
            const ayahsBySurah = Map.groupBy(ayahs, Struct.get('surah'));
            const named = Array.dedupeWith(surahs, sameNumber);
            const numbers = named.map(Struct.get('number'));
            yield* Effect.fromResult(Result.liftPredicate(Array.difference(ayahsBySurah.keys(), numbers), Array.isReadonlyArrayEmpty, (orphans) => SearchError.of({ subject: 'surah', query: Option.some(orphans.join(', ')), candidates: numbers.map(String) })));
            return yield* Schema.decodeEffect(Corpus)({
                ...Record.getSomes({ riwayah: csv.riwayah }),
                surahs: Array.sortWith(named, Struct.get('number'), Order.Number).map(({ number, name }) => ({
                    number,
                    names: titled(number, [name]),
                    ayahs: Array.dedupeAdjacentWith(Array.sortWith(Array.map(ayahsBySurah.get(number) ?? [], Struct.omit(['surah'])), Struct.get('number'), Order.Number), sameNumber),
                })),
                pages: [],
            });
        }),
        Mushaf: Effect.fn('Corpus.decode')(function* (source) {
            const mushaf = yield* Option.match(source.json, {
                onNone: () => Effect.tryPromise({ try: () => Mushaf.hafs(), catch: QuranError.from({ _tag: 'Unreadable' }, 'bundled Hafs mushaf') }),
                onSome: (text) => Effect.try({ try: () => Mushaf.fromJson(text), catch: QuranError.from({ _tag: 'Unreadable' }, 'mushaf JSON') }),
            });
            const [, riwayah] = yield* SearchError.single(Record.toEntries({ bazzi: 'Bazzi', duri: 'Douri', hafs: 'Hafs', qalun: 'Qalun', qunbul: 'Qunbul', shubah: 'Shuba', susi: 'Sousi', warsh: 'Warsh' } as const satisfies Record.ReadonlyRecord<string, RiwayaName>), {
                subject: 'mushaf key',
                query: Option.some(mushaf.key),
                names: ([key]) => Array.of(key),
            });
            return yield* Schema.decodeEffect(Corpus)({
                riwayah,
                surahs: mushaf.surahs.map((surah) => {
                    const basmalah = Option.map(Option.fromNullOr(surah.basmalah), (span) => span.render(source.render));
                    return { number: surah.number, names: titled(surah.number, [surah.nameAr, surah.nameEn]), ayahs: surah.ayahs.map((ayah) => ({ number: ayah.number, text: ayah.render(source.render), ...Record.getSomes({ basmalah: ayah.number === 1 ? basmalah : Option.none() }) })) };
                }),
                pages: yield* Schema.decodeUnknownEffect(Corpus.fields.pages)(mushaf.pages.map((page) => page.lines.map((line) => line.render({ ...source.render, ayahMarks: true })))),
            });
        }),
    });

    // --- [LOOKUPS]

    readonly #ayahs = new Map(this.surahs.map(({ number, ayahs }) => [number, new Map(ayahs.map((ayah) => [ayah.number, ayah] as const))] as const));

    select(selection: Selection) {
        return Corpus.Selection.match(selection, {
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

    surah(query: string) {
        return SearchError.single(this.surahs, { subject: 'surah', query: Option.some(query), names: ({ names, number }) => Array.append(names, String(number)) });
    }

    ayah(reference: SurahAyah): Effect.Effect<Ayah, SearchError> {
        const [surah, number] = reference;
        return Effect.fromOption(Option.fromUndefinedOr(this.#ayahs.get(surah)).pipe(Option.flatMapNullishOr((ayahs) => ayahs.get(number))), () => SearchError.of({ subject: 'ayah text', query: Option.some(formatSurahAyah(reference)) }));
    }

    page(number: number) {
        return Effect.fromOption(Array.get(this.pages, number - 1), () => SearchError.of({ subject: 'page', query: Option.some(String(number)), candidates: this.pages.map((_, index) => String(index + 1)) })).pipe(
            Effect.map((lines) => ({
                text: lines.join(SEPARATOR.line),
                lines: Array.mapAccum(lines, 0, (start, text) => [start + text.length + SEPARATOR.line.length, { text, start, end: start + text.length }] as const)[1],
            })),
        );
    }

    // --- [TEXT]

    text<E, R>(selection: Selection, { separator, covers, digits }: { readonly separator: string; readonly covers: (marks: string) => Effect.Effect<(text: string) => boolean, E, R>; readonly digits: Option.Option<Digits> }) {
        return this.select(selection).pipe(
            Effect.flatMap((ayahs) => Effect.flatMap(covers(ayahs.flatMap((ayah) => ayah.marks(digits)).join('')), (covered) => Effect.forEach(ayahs, (ayah) => ayah.marked(separator, covered, digits)))),
            Effect.map(Array.join('')),
        );
    }

    // --- [TAJWEED]

    static readonly #annotations = Effect.tryPromise({ try: () => import('@quran.ws/tajwid-annotations', { with: { type: 'json' } }), catch: QuranError.from({ _tag: 'Unreadable' }, 'tajweed annotations') }).pipe(
        Effect.flatMap(({ default: annotations }) => Effect.mapError(decodeAnnotations(annotations), QuranError.from({ _tag: 'Unreadable' }, 'tajweed annotations'))),
        Effect.cached,
        Effect.runSync,
    );
    readonly #edition = Effect.gen({ self: this }, function* () {
        const digest = yield* Digest.Digest;
        const ordered = Array.sort(
            this.surahs.flatMap(({ number, ayahs }) => ayahs.map((ayah) => ({ surah: number, ayah: ayah.number, text: ayah.text }))),
            Order.Struct({ surah: Order.Number, ayah: Order.Number }),
        );
        return yield* digest.digestHex(Digest.sha256, new TextEncoder().encode(ordered.map(({ surah, ayah, text }) => `${surah}:${ayah}${SEPARATOR.field}${text}`).join(SEPARATOR.record)));
    }).pipe(Effect.cached, Effect.runSync);

    tajweed(reference: SurahAyah): Effect.Effect<readonly { readonly start: number; readonly end: number; readonly rule: string }[], SearchError | QuranError, Digest.Digest> {
        return Effect.gen({ self: this }, function* () {
            const { text } = yield* this.ayah(reference);
            const [annotations] = yield* Effect.all([Corpus.#annotations, this.#edition]).pipe(
                Effect.filterOrFail(
                    ([held, edition]) => edition === held.edition.sha256,
                    ([held, edition]) => QuranError.of({ _tag: 'Mismatched', expected: held.edition.sha256, actual: edition }, 'tajweed edition sha256'),
                ),
            );
            const offsets = Array.scan(Array.fromIterable(text), 0, (offset, point) => offset + point.length);
            return yield* Effect.forEach(Record.get(annotations.spans, formatSurahAyah(reference)).pipe(Option.getOrElse(Array.empty)), ([start, finish, rule]) =>
                Effect.fromOption(Option.all({ start: Array.get(offsets, start), end: Array.get(offsets, finish), rule: Array.get(annotations.ruleIds, rule) }), () => QuranError.of({ _tag: 'Unreadable' }, `tajweed span ${start}-${finish} of ${formatSurahAyah(reference)}`)),
            );
        });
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
    return range.maximum <= end && numbers.some(Number.between(range)) ? Effect.succeed(range) : SearchError.of({ subject, query: Option.some(`${range.minimum}-${range.maximum}`), candidates: numbers.map(String) });
};
const counted = Effect.fnUntraced(function* (corpus: Corpus, { part, number, ...bounds }: Omit<Extract<Selection, { readonly _tag: 'Part' }>, '_tag'>) {
    const data = getListsOfRiwaya(yield* Effect.fromOption(corpus.riwayah, () => SearchError.of({ subject: `riwayah counting ${part}`, candidates: Riwayah.literals })));
    const quarters = data.meta.numRubAlHizbs / data.meta.numHizbs;
    const references = yield* Effect.try({
        try: () => (part === 'hizb' ? Array.range((number - 1) * quarters + 1, number * quarters).flatMap((quarter) => Array.fromIterable(ayahsInPart('rubAlHizb', quarter, data))) : Array.fromIterable(ayahsInPart(part, number, data))),
        catch: () => SearchError.of({ subject: `${part} in ${data.meta.riwayaName}`, query: Option.some(String(number)), candidates: (part === 'hizb' ? Array.range(1, data.meta.numHizbs) : (generatePartBlocks(part, data) ?? []).map((_, index) => index + 1)).map(String) }),
    });
    const { minimum, maximum } = yield* spanned(`ayah in ${part} ${number}`, bounds, Array.range(1, references.length));
    return yield* Effect.validate(references.slice(minimum - 1, maximum), (reference) => corpus.ayah(reference)).pipe(Effect.mapError((missing) => SearchError.of({ subject: 'ayah text', query: Option.some(Array.filterMap(missing, ({ query }) => Result.fromOption(query, Function.constVoid)).join(', ')) })));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Corpus };
