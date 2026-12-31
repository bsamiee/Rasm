import type { Label, Scheme, SchemeSpan, Span, Tajweed, TajweedOptions } from '@quran.ws/tajweed';
import { AYAH_MARK, ayahMark, type MarkKind, Mushaf } from '@quran.ws/text';
import { Digits } from '@rasm/intl/digits';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Effect, Function, MutableHashMap, Option, Order, Predicate, Record, Schema, SchemaGetter, Stream, Struct, UndefinedOr } from 'effect';
import { Csv } from 'effect/encoding';
import { type AyahMeta, convertAyahSpan, getListsOfRiwaya, partNames, QuranRiwaya, type RiwayaName, type SurahAyahSegment } from 'quran-meta';
import { getSurahNamesAsync, languages } from 'quran-meta/i18n/async';
import { QuranError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const MUSHAF_RIWAYAH = { bazzi: 'Bazzi', duri: 'Douri', hafs: 'Hafs', qalun: 'Qalun', qunbul: 'Qunbul', shubah: 'Shuba', susi: 'Sousi', warsh: 'Warsh' } as const satisfies Record.ReadonlyRecord<string, RiwayaName>;
const PARTS = [...partNames, 'hizb'] as const;
const REFERENCE_ORDER: Order.Order<typeof Reference.Type> = Order.Tuple([Order.Number, Order.Number]);
const SELECTION = new RegExp(String.raw`^\s*(?:(?<part>${PARTS.join('|')})\s*(?<number>\d+)|(?<surah>.+?))(?:(?:\s*:\s*|\s+)(?<from>\d+)(?:\s*(?<open>\p{Pd})\s*(?:(?:(?<last>\d+)\s*:\s*)?(?<to>\d+))?)?)?\s*$`, 'iv');

// --- [TYPES] ---------------------------------------------------------------------------

const Ordinal = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const AyahRow = Schema.Struct({ surah: Digits.Numeral, number: Digits.Numeral, text: Schema.String });
const Bounds = Schema.Struct({ from: Schema.optional(Ordinal), to: Schema.optional(Ordinal) });
const Languages = Schema.Literals(languages).pipe(Schema.Array, Schema.optional);
const Reference = Schema.Tuple([Ordinal, Ordinal]);
const Riwayah = Schema.Literals(Record.values(MUSHAF_RIWAYAH));
const SurahRow = Schema.Struct({ number: Digits.Numeral, name: Schema.String });

const headers = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>) => Schema.Struct(Struct.Record(Struct.keys(row.fields), Schema.String));

class Corpus extends Schema.Class<Corpus, { readonly brand: unique symbol }>('Corpus')(
    Schema.Struct({
        riwayah: Schema.OptionFromOptionalKey(Riwayah),
        font: Schema.OptionFromOptionalKey(Schema.Struct({ family: Schema.String, sha256: Schema.String, url: Schema.NullOr(Schema.String) })),
        surahs: Schema.Array(Schema.Struct({ number: Schema.Int, names: Schema.NonEmptyArray(Schema.String) })),
        ayahs: Schema.Array(Schema.Struct({ reference: Reference, text: Schema.String, modern: Schema.String.pipe(Schema.Array, Schema.OptionFromOptionalKey), basmalah: Schema.OptionFromOptionalKey(Schema.String) })),
        pages: Schema.Struct({ line: Schema.Natural, text: Schema.String, reference: Schema.OptionFromOptionalKey(Reference) }).pipe(Schema.Array, Schema.Array),
    }).check(
        Schema.makeFilter(({ riwayah, surahs, ayahs }) => {
            const missing = Option.toArray(riwayah).flatMap((name) => {
                const quran = countingOf(name);
                return [...surahs.filter(({ number }) => !quran.isValidSurah(number)).map(({ number }) => String(number)), ...ayahs.filter(({ reference: [surah, number] }) => !quran.isValidSurahAyah([surah, number])).map(({ reference }) => reference.join(':'))];
            });
            return Array.isReadonlyArrayEmpty(missing) || `${Option.getOrUndefined(riwayah)} counts no ${missing.join(', ')}`;
        }),
    ),
) {
    static readonly Columns = Schema.Struct({ ayahs: headers(AyahRow), surahs: headers(SurahRow) });
    static readonly RenderOptions = Schema.Struct({ marks: Schema.optionalKey(Schema.Union([Schema.Boolean, Schema.Literals(['waqf', 'division', 'sajdah', 'sajdah_line', 'sah', 'raised_dot'] as const satisfies readonly MarkKind[]).pipe(Schema.Array, Schema.mutable)])), lines: Schema.optionalKey(Schema.Boolean) });

    static readonly Source = Schema.TaggedUnion({
        Csv: { ayahs: Schema.String, surahs: Schema.String, columns: Corpus.Columns, riwayah: Schema.optional(Riwayah), languages: Languages },
        Mushaf: { json: Schema.optional(Schema.String), render: Schema.optional(Corpus.RenderOptions), pages: Schema.optional(Schema.Boolean), languages: Languages },
    });

    static readonly Reference = Reference;
    static readonly Selection = Schema.TaggedUnion({ Surah: { surah: Schema.String, ...Bounds.fields }, Part: { part: Schema.Literals(PARTS), number: Ordinal, ...Bounds.fields }, Range: { from: Reference, to: Reference } });

    static readonly #format = Corpus.Selection.match({ Surah: ({ surah, from, to }) => `${surah}${formatBounds({ from, to })}`, Part: ({ part, number, from, to }) => `${part} ${number}${formatBounds({ from, to })}`, Range: ({ from, to }) => `${from.join(':')}-${to.join(':')}` });

    static readonly SelectionFromString = Schema.String.pipe(
        Schema.decodeTo(Corpus.Selection, {
            decode: SchemaGetter.transform((text) => {
                const { part: partName = '', number, surah = text, from, open, last, to } = SELECTION.exec(Digits.fold(text))?.groups ?? {};
                const part = PARTS.find((name) => name.toLowerCase() === partName.toLowerCase());
                const bounds = { from: UndefinedOr.map(from, Number), to: UndefinedOr.map(open === undefined ? from : to, Number) };
                const selection = part === undefined ? { _tag: 'Surah' as const, surah: surah.trim(), ...bounds } : { _tag: 'Part' as const, part, number: Number(number), ...bounds };
                return last === undefined ? selection : { _tag: 'Range' as const, from: [Number(surah), Number(from)] as const, to: [Number(last), Number(to)] as const };
            }),
            encode: SchemaGetter.transform(Corpus.#format),
        }),
    );

    readonly #ayahs = new Map(
        globalThis.Array.from(
            Map.groupBy(this.ayahs, ({ reference }) => reference[0]),
            ([surah, ayahs]) => [surah, { references: ayahs.map(Struct.get('reference')), verses: new Map(ayahs.map((ayah) => [ayah.reference[1], ayah] as const)) }] as const,
        ),
    );

    readonly #counting = Option.map(this.riwayah, countingOf);

    // --- [DECODING]

    static readonly decode = Corpus.Source.match({
        Csv: Effect.fn('Corpus.decode')(function* ({ ayahs, surahs, columns, riwayah, languages: preferredLanguages }) {
            const [ayahRows, surahRows, namesOf] = yield* Effect.all([decodeRows(AyahRow, ayahs, columns.ayahs), decodeRows(SurahRow, surahs, columns.surahs), surahNames(preferredLanguages)]);
            const numbers = Array.dedupe(surahRows.map(Struct.get('number')));
            const orphans = Array.difference(Array.dedupe(ayahRows.map(Struct.get('surah'))), numbers);
            yield* Array.isReadonlyArrayEmpty(orphans) ? Effect.void : SearchError.of({ _tag: 'Missing' }, 'surah', undefined, { query: orphans.join(', '), candidates: numbers.map(String) });
            return yield* Corpus.#make({
                riwayah: Option.fromUndefinedOr(riwayah),
                font: Option.none(),
                surahs: Array.dedupeAdjacentWith(Array.sortWith(surahRows, Struct.get('number'), Order.Number), (left, right) => left.number === right.number).map(({ number, name }) => ({ number, names: namesOf(number, [name]) })),
                ayahs: Array.dedupeAdjacentWith(
                    Array.sortWith(ayahRows, ({ surah, number }) => [surah, number] as const, REFERENCE_ORDER),
                    (left, right) => left.surah === right.surah && left.number === right.number,
                ).map(({ surah, number, text }) => ({ reference: [surah, number] as const, text, modern: Option.none(), basmalah: Option.none() })),
                pages: [],
            });
        }),
        Mushaf: Effect.fn('Corpus.decode')(function* ({ json, render, pages = true, languages: preferredLanguages }) {
            const mushaf = yield* json === undefined ? Effect.tryPromise({ try: () => Mushaf.hafs(), catch: QuranError.from({ _tag: 'Unreadable' }, 'bundled Hafs mushaf') }) : Effect.try({ try: () => Mushaf.fromJson(json), catch: QuranError.from({ _tag: 'Unreadable' }, 'mushaf JSON') });
            const [, riwayah] = yield* lookup(Record.toEntries(MUSHAF_RIWAYAH), { subject: 'mushaf key', name: mushaf.key, names: ([key]) => Array.of(key) });
            const namesOf = yield* surahNames(preferredLanguages);
            return yield* Corpus.#make({
                riwayah: Option.some(riwayah),
                font: Option.some(mushaf.font),
                surahs: mushaf.surahs.map(({ number, nameAr, nameEn }) => ({ number, names: namesOf(number, [nameAr, nameEn]) })),
                ayahs: mushaf.surahs.flatMap((surah) =>
                    surah.ayahs.map((ayah) => ({
                        reference: [surah.number, ayah.number] as const,
                        text: ayah.render(render),
                        modern: Option.fromNullOr(ayah.rasm_imlai).pipe(Option.map((words) => Array.zipWith(words, ayah.words, (modernWord, word) => modernWord ?? word))),
                        basmalah: Option.fromNullOr(ayah.number === 1 ? surah.basmalah : null).pipe(Option.map((span) => span.render(render))),
                    })),
                ),
                pages: (pages ? mushaf.pages : []).map((page) => page.lines.flatMap((line, index) => printedParts(line).map(({ text, reference }) => ({ line: index, text: text.render({ ...render, ayahMarks: true }), reference })))),
            });
        }),
    });

    static readonly #make = (input: Parameters<typeof Corpus.makeEffect>[0]) => Effect.mapError(Corpus.makeEffect(input), (issue) => new Schema.SchemaError(issue));

    // --- [LOOKUPS]

    surah(name: string) {
        return lookup(this.surahs, { subject: 'surah', name, names: ({ names, number }) => Array.append(names, String(number)) });
    }

    ayah(reference: typeof Reference.Type): Effect.Effect<Corpus['ayahs'][number], SearchError> {
        return Effect.fromOption(Option.fromUndefinedOr(this.#ayahs.get(reference[0])?.verses.get(reference[1])), () => SearchError.of({ _tag: 'Missing' }, 'ayah text', undefined, { query: reference.join(':') }));
    }

    page(number: number) {
        return Effect.fromOption(Array.get(this.pages, number - 1), () => SearchError.of({ _tag: 'Missing' }, 'page', undefined, { query: String(number), candidates: this.pages.map((_, index) => String(index + 1)) })).pipe(
            Effect.map((parts) => {
                const text = parts.map(Struct.get('text')).join(' ');
                const [, positionedParts] = Array.mapAccum(parts, 0, (start, part) => [start + part.text.length + 1, { ...part, start, end: start + part.text.length }]);
                const lines = Record.values(Array.groupBy(positionedParts, ({ line }) => `${line}`)).map((line) => {
                    const { start } = Array.headNonEmpty(line);
                    const { end } = Array.lastNonEmpty(line);
                    return { text: text.slice(start, end), start, end, ayahs: Array.getSomes(line.map(({ reference, start: from, end: to }) => Option.map(reference, (ayahReference) => ({ reference: ayahReference, start: from, end: to })))) };
                });
                return { text, lines };
            }),
        );
    }

    search(text: string) {
        return Corpus.#rank(this.ayahs, text).map(({ item, score, ranges }) => ({
            ayah: item,
            score,
            ranges: () =>
                Array.match(ranges('modern'), {
                    onEmpty: () => [...ranges('text')],
                    onNonEmpty: (matches) => {
                        const starts = Array.scan(Option.getOrElse(item.modern, Array.empty<string>), 0, (start, word) => start + word.length + 1);
                        const wordAt = (offset: number) => starts.findLastIndex((start) => start <= offset);
                        const words = Array.fromIterable(item.text.matchAll(/\S+/gv)).flatMap(({ 0: word, index }) => (/\p{L}/v.test(word) ? [[index, index + word.length] as const] : []));
                        return [...ranges('text'), ...matches.flatMap(([start, end]) => words.slice(wordAt(start), wordAt(end) + 1))];
                    },
                }),
        }));
    }

    static readonly #rank = SearchMatcher.default.rank({ fields: { modern: { value: ({ modern }: Corpus['ayahs'][number]) => Option.toArray(Option.map(modern, Array.join('\n'))), initials: false }, text: { value: Struct.get('text'), initials: false } } });

    // --- [COUNTING]

    select(selection: typeof Corpus.Selection.Type) {
        return Corpus.Selection.match(selection, {
            Surah: ({ surah, from = 1, to }) => Effect.flatMap(this.surah(surah), ({ number }) => Effect.map(this.#referencesOf('surah', number), (references) => ({ references, from: [number, from] as const, to: to === undefined ? references.at(-1) : ([number, to] as const) }))),
            Part: ({ part, number, from = 1, to }) => Effect.map(this.#referencesOf(part, number), (references) => ({ references, from: references[from - 1], to: references.at(to === undefined ? -1 : to - 1) })),
            Range: ({ from, to }) =>
                Effect.map(
                    Effect.forEach(Array.range(from[0], to[0]), (surah) => this.#referencesOf('surah', surah)),
                    (references) => ({ references: references.flat(), from, to }),
                ),
        }).pipe(
            Effect.flatMap(({ references, from, to }) => {
                const isCounted = [from, to].every((end) => references.some(([surah, number]) => surah === end?.[0] && number >= end[1]));
                const selectedReferences = from === undefined || to === undefined || !isCounted ? [] : references.filter(Order.isBetween(REFERENCE_ORDER)({ minimum: from, maximum: to }));
                return Array.isReadonlyArrayEmpty(selectedReferences) ? SearchError.of({ _tag: 'Missing' }, 'ayah', undefined, { query: Corpus.#format(selection), candidates: references.map((reference) => reference.join(':')) }) : Effect.succeed(selectedReferences);
            }),
            Effect.flatMap(Effect.validate((reference) => this.ayah(reference))),
            Effect.mapError((missing) => (Array.isArray(missing) ? SearchError.of({ _tag: 'Missing' }, 'ayah text', undefined, { query: missing.map(Struct.get('query')).join(', ') }) : missing)),
        );
    }

    position(reference: typeof Reference.Type): Effect.Effect<AyahMeta, SearchError> {
        return Effect.map(this.#locate(reference), ({ quran, verse }) => quran.getAyahMeta(quran.findAyahIdBySurah(...verse)));
    }

    convert(reference: typeof Reference.Type, to: typeof Riwayah.Type): Effect.Effect<SurahAyahSegment, SearchError> {
        return Effect.map(this.#locate(reference), ({ quran, verse }) => convertAyahSpan(...verse, quran.riwayaName, to));
    }

    readonly #locate = (reference: typeof Reference.Type) =>
        Effect.fromOption(this.#counting, refuseUncounted('ayahs')).pipe(
            Effect.flatMap((quran) => {
                const verse: [unknown, unknown] = [...reference];
                return quran.isValidSurahAyah(verse) ? Effect.succeed({ quran, verse }) : SearchError.of({ _tag: 'Missing' }, `ayah in ${quran.riwayaName}`, undefined, { query: reference.join(':') });
            }),
        );

    readonly #referencesOf = (part: (typeof PARTS)[number], number: number): Effect.Effect<readonly (typeof Reference.Type)[], SearchError> =>
        Option.match(this.#counting, {
            onNone: () => (part === 'surah' ? Effect.succeed(this.#ayahs.get(number)?.references ?? []) : refuseUncounted(part)()),
            onSome: (quran) => {
                const { unit, each } = part === 'hizb' ? { unit: 'rubAlHizb' as const, each: quran.meta.numRubAlHizbs / quran.meta.numHizbs } : { unit: part, each: 1 };
                return Effect.try({
                    try: () => Array.makeBy(each, (index) => (number - 1) * each + index + 1).flatMap((unitNumber) => Array.fromIterable(quran.ayahsInPart(unit, unitNumber))),
                    catch: () => SearchError.of({ _tag: 'Missing' }, `${part} in ${quran.riwayaName}`, undefined, { query: String(number), candidates: Array.chunksOf(quran.generatePartBlocks(unit) ?? [], each).map((_, index) => String(index + 1)) }),
                });
            },
        });

    // --- [TEXT]

    static marks(number: number, digits?: Digits) {
        const latinMark = ayahMark(number);
        const mark = digits?.format(latinMark) ?? latinMark;
        return [mark, `\u{FD3F}${mark.slice(AYAH_MARK.length)}\u{FD3E}`] as const;
    }

    text<E = never, R = never>(
        selection: typeof Corpus.Selection.Type,
        {
            separator = '\n',
            digits,
            basmalah = true,
            covers = () => Effect.succeed(Function.constTrue),
        }: { readonly separator?: string | undefined; readonly digits?: Digits | undefined; readonly basmalah?: boolean | undefined; readonly covers?: ((marks: string) => Effect.Effect<(text: string) => boolean, E, R>) | undefined } = {},
    ) {
        return Effect.gen({ self: this }, function* () {
            const verses = Array.map(yield* this.select(selection), (ayah) => ({ ...ayah, marks: Corpus.marks(ayah.reference[1], digits) }));
            const isCovered = yield* covers(verses.flatMap(({ marks }) => marks).join(''));
            const lines = yield* Effect.forEach(verses, ({ basmalah: opening, marks, reference, text }) =>
                Effect.fromOption(Array.findFirst(marks, isCovered), SearchError.from({ _tag: 'Missing' }, 'ayah mark covered by face', { query: String(reference[1]), candidates: marks })).pipe(Effect.map((mark) => [...(basmalah ? Option.toArray(opening) : []), `${text}\u{A0}${mark}`])),
            );
            return lines.flat().join(separator);
        });
    }

    tajweed(reference: typeof Reference.Type, { scheme, ...options }: TajweedOptions & { readonly scheme?: Scheme | undefined } = {}): Effect.Effect<readonly (Span & Partial<Pick<SchemeSpan, 'classId' | 'color' | 'priority'>> & { readonly label: Label | undefined })[], SearchError | QuranError> {
        return Effect.gen({ self: this }, function* () {
            yield* Option.contains(this.riwayah, 'Hafs') ? Effect.void : SearchError.of({ _tag: 'Missing' }, 'riwayah with tajweed rules', undefined, { query: Option.getOrUndefined(this.riwayah), candidates: ['Hafs'] });
            const { text } = yield* this.ayah(reference);
            const [tajweed, rules] = yield* Effect.all([
                Effect.tryPromise({ try: () => import('@quran.ws/tajweed'), catch: rulesUnreadable }),
                Effect.tryPromise({ try: (): Promise<{ readonly default: unknown }> => import('@quran.ws/tajweed-rules', { with: { type: 'json' } }), catch: rulesUnreadable }).pipe(Effect.map(Struct.get('default')), Effect.filterOrFail(isRuleCorpus, rulesUnreadable)),
            ]);
            const engine = Option.getOrElse(MutableHashMap.get(Corpus.#engines, options), () => {
                const created = new tajweed.Tajweed(rules, options);
                MutableHashMap.set(Corpus.#engines, options, created);
                return created;
            });
            const labels = Corpus.#labels(rules);
            const spans = engine.analyze(text);
            return (scheme === undefined ? spans : tajweed.applyScheme(text, spans, scheme)).map((span) => ({ ...span, label: labels.get(span.hukumId) }));
        });
    }

    static readonly #engines = MutableHashMap.empty<TajweedOptions, Tajweed>();
    static readonly #labels = Function.memoize((rules: ConstructorParameters<typeof Tajweed>[0]) => new Map(rules.hukums.map(({ id, label }) => [id, label])));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const countingOf = (riwayah: RiwayaName) => QuranRiwaya.create(getListsOfRiwaya(riwayah));
const decodeRows = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>, text: string, columns: { readonly [K in keyof F]: string }) => Stream.make(text).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(row.pipe(Schema.encodeKeys(columns)))({ headers: true, ignoreEmptyLines: true })), Stream.runCollect);
const formatBounds = ({ from, to }: typeof Bounds.Type) => (from === undefined && to === undefined ? '' : `:${from ?? 1}${from === to ? '' : `-${to ?? ''}`}`);
const isRuleCorpus = (value: unknown): value is ConstructorParameters<typeof Tajweed>[0] => Predicate.hasProperty(value, 'rules');
const refuseUncounted = (subject: string) => SearchError.from({ _tag: 'Missing' }, `riwayah counting ${subject}`, { candidates: Riwayah.literals });
const rulesUnreadable = QuranError.from({ _tag: 'Unreadable' }, 'tajweed rules');

const printedParts = (line: Mushaf['pages'][number]['lines'][number]) => {
    const starts = Array.dedupe([line.start, ...line.ayahs.map(({ start }) => Math.max(line.start, start))]);
    return starts.map((start, index) => {
        const ayah = line.mushaf.ayahAt(start);
        return { text: line.mushaf.span(start, starts[index + 1] ?? line.end), reference: Option.map(Option.fromNullOr(ayah), ({ surah, number }) => [surah.number, number] as const) };
    });
};

const surahNames = (preferredLanguages: readonly (typeof languages)[number][] = []) =>
    Effect.forEach([...preferredLanguages, 'ar' as const, 'en' as const], (language) => Effect.tryPromise({ try: () => getSurahNamesAsync(language), catch: QuranError.from({ _tag: 'Unreadable' }, `surah names in ${language}`) }), { concurrency: 'unbounded' }).pipe(
        Effect.map((tables) => (number: number, sourceNames: Array.NonEmptyReadonlyArray<string>) => {
            const [preferred, standard] = Array.splitAt(
                tables.map((table) => table[number] ?? []),
                preferredLanguages.length,
            );
            return Array.dedupe(Array.appendAll(Array.prependAll(sourceNames, preferred.flat()), standard.flat()));
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Corpus };
