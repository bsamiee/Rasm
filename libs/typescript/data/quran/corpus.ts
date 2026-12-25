import { fold, type MarkKind, Mushaf } from '@quran.ws/text';
import { Digits } from '@rasm/format/digits';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Effect, Equivalence, flow, Function, Number, Option, Order, Record, Schema, SchemaGetter, Stream, Struct, UndefinedOr } from 'effect';
import { Digest } from 'effect/crypto';
import { Csv } from 'effect/encoding';
import { type AyahMeta, ayahsInPart, checkValidSurahAyahPair, convertAyahSpan, findAyahIdBySurah, generatePartBlocks, getAyahMeta, getListsOfRiwaya, isValidSurah, isValidSurahAyah, partNames, type RiwayaName, type SurahAyahSegment, surahNamesAr, surahNamesEn } from 'quran-meta';
import { Ayah } from '#/ayah';
import { QuranError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const MUSHAF_RIWAYAH = { bazzi: 'Bazzi', duri: 'Douri', hafs: 'Hafs', qalun: 'Qalun', qunbul: 'Qunbul', shubah: 'Shuba', susi: 'Sousi', warsh: 'Warsh' } as const satisfies Record.ReadonlyRecord<string, RiwayaName>;
const PARTS = [...partNames, 'hizb'] as const;
const SELECTION = new RegExp(`^(?:(?<part>${PARTS.join('|')}) (?<number>\\d+)|(?<surah>.+?))(?::(?<from>\\d+)(?:(?<open>-)(?:(?:(?<last>\\d+):)?(?<to>\\d+))?)?)?$`, 'v');

// --- [TYPES] ---------------------------------------------------------------------------

const headers = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>) => Schema.Struct(Struct.Record(Struct.keys(row.fields), Schema.String));
const AyahRow = Schema.Struct({ surah: Digits.Numeral, number: Digits.Numeral, text: Schema.String });
const SurahRow = Schema.Struct({ number: Digits.Numeral, name: Schema.String });
const Ordinal = Schema.Int.check(Schema.isGreaterThanOrEqualTo(1));
const Bounds = Schema.Struct({ from: Schema.optional(Ordinal), to: Schema.optional(Ordinal) });
const Reference = Schema.Tuple([Ordinal, Ordinal]);
const Riwayah = Schema.Literals(Record.values(MUSHAF_RIWAYAH));
const Line = Schema.Struct({ text: Schema.String, ayahs: Schema.Struct({ reference: Reference, start: Schema.Natural, end: Schema.Natural }).pipe(Schema.Array) });
const Annotations = Schema.Struct({ edition: Schema.Struct({ id: Schema.String, sha256: Schema.String }), ruleIds: Schema.Array(Schema.String), spans: Schema.Record(Schema.String, Schema.Array(Schema.Tuple([Schema.Natural, Schema.Natural, Schema.Natural]))) });
const annotationsUnreadable = QuranError.from({ _tag: 'Unreadable' }, 'tajweed annotations');

class Corpus extends Schema.Class<Corpus, { readonly brand: unique symbol }>('Corpus')(
    Schema.Struct({ riwayah: Schema.OptionFromOptionalKey(Riwayah), surahs: Schema.Array(Schema.Struct({ number: Schema.Int, names: Schema.NonEmptyArray(Schema.String) })), ayahs: Schema.Array(Ayah), pages: Line.pipe(Schema.Array, Schema.Array) }).check(
        Schema.makeFilter(({ riwayah, surahs, ayahs }) =>
            Option.match(riwayah, {
                onNone: () => true,
                onSome: (name) => {
                    const data = getListsOfRiwaya(name);
                    const missing = [...surahs.filter(({ number }) => !isValidSurah(number, data.meta)).map(({ number }) => String(number)), ...ayahs.filter(({ surah, number }) => !isValidSurahAyah([surah, number], data)).map(({ reference }) => reference.join(':'))];
                    return Array.isReadonlyArrayEmpty(missing) || `${name} counts no ${missing.join(', ')}`;
                },
            }),
        ),
    ),
) {
    static readonly Columns = Schema.Struct({ ayahs: headers(AyahRow), surahs: headers(SurahRow) });
    static readonly RenderOptions = Schema.Struct({ marks: Schema.optionalKey(Schema.Union([Schema.Boolean, Schema.Literals(['waqf', 'division', 'sajdah', 'sajdah_line', 'sah', 'raised_dot'] as const satisfies readonly MarkKind[]).pipe(Schema.Array, Schema.mutable)])), lines: Schema.optionalKey(Schema.Boolean) });
    static readonly Source = Schema.TaggedUnion({ Csv: { ayahs: Schema.String, surahs: Schema.String, columns: Corpus.Columns, riwayah: Schema.optional(Riwayah) }, Mushaf: { json: Schema.optional(Schema.String), render: Schema.optional(Corpus.RenderOptions) } });
    static readonly Reference = Reference;
    static readonly Selection = Schema.TaggedUnion({ Surah: { surah: Schema.String, ...Bounds.fields }, Part: { part: Schema.Literals(PARTS), number: Ordinal, ...Bounds.fields }, Range: { from: Reference, to: Reference } });
    static readonly SelectionFromString = Schema.String.pipe(
        Schema.decodeTo(Corpus.Selection, {
            decode: SchemaGetter.transform((text) => {
                const { part, number, surah = text, from, open, last, to } = SELECTION.exec(Digits.fold(text))?.groups ?? {};
                const bounds = { from: UndefinedOr.map(from, globalThis.Number), to: UndefinedOr.map(open === undefined ? from : to, globalThis.Number) };
                const within = Array.findFirst(PARTS, (held) => held === part).pipe(Option.match({ onNone: () => ({ _tag: 'Surah' as const, surah, ...bounds }), onSome: (held) => ({ _tag: 'Part' as const, part: held, number: globalThis.Number(number), ...bounds }) }));
                return last === undefined ? within : { _tag: 'Range' as const, from: [globalThis.Number(surah), globalThis.Number(from)] as const, to: [globalThis.Number(last), globalThis.Number(to)] as const };
            }),
            encode: SchemaGetter.transform(Corpus.Selection.match({ Surah: ({ surah, ...bounds }) => `${surah}${formatBounds(bounds)}`, Part: ({ part, number, ...bounds }) => `${part} ${number}${formatBounds(bounds)}`, Range: ({ from, to }) => `${from.join(':')}-${to.join(':')}` })),
        }),
    );

    // --- [DECODING]

    static readonly #make = (input: Parameters<typeof Corpus.makeEffect>[0]) => Effect.mapError(Corpus.makeEffect(input), (issue) => new Schema.SchemaError(issue));
    static readonly decode = Corpus.Source.match({
        Csv: Effect.fn('Corpus.decode')(function* ({ ayahs, surahs, columns, riwayah }) {
            const rows = yield* Effect.all({ ayahs: decodeRows(AyahRow, ayahs, columns.ayahs), surahs: decodeRows(SurahRow, surahs, columns.surahs) });
            const numbers = Array.dedupe(rows.surahs.map(Struct.get('number')));
            const orphans = Array.difference(Array.dedupe(rows.ayahs.map(Struct.get('surah'))), numbers);
            yield* Array.isReadonlyArrayEmpty(orphans) ? Effect.void : SearchError.of({ _tag: 'Missing' }, 'surah', undefined, { query: orphans.join(', '), candidates: numbers.map(String) });
            return yield* Corpus.#make({
                riwayah: Option.fromUndefinedOr(riwayah),
                surahs: Array.dedupeAdjacentWith(Array.sortWith(rows.surahs, Struct.get('number'), Order.Number), Equivalence.mapInput(Equivalence.Number, Struct.get('number'))).map(({ number, name }) => ({ number, names: namesOf(number, [name]) })),
                ayahs: Array.dedupeAdjacentWith(Array.sort(rows.ayahs, ayahOrder), (left, right) => ayahOrder(left, right) === 0).map((row) => Ayah.make({ ...row, basmalah: Option.none() })),
                pages: [],
            });
        }),
        Mushaf: Effect.fn('Corpus.decode')(function* ({ json, render }) {
            const mushaf = yield* json === undefined ? Effect.tryPromise({ try: () => Mushaf.hafs(), catch: QuranError.from({ _tag: 'Unreadable' }, 'bundled Hafs mushaf') }) : Effect.try({ try: () => Mushaf.fromJson(json), catch: QuranError.from({ _tag: 'Unreadable' }, 'mushaf JSON') });
            const [, riwayah] = yield* lookup(Record.toEntries(MUSHAF_RIWAYAH), { subject: 'mushaf key', name: mushaf.key, names: ([key]) => Array.of(key) });
            const print = (start: number, end: number) => mushaf.span(start, end).render({ ...render, ayahMarks: true });
            return yield* Corpus.#make({
                riwayah: Option.some(riwayah),
                surahs: mushaf.surahs.map(({ number, nameAr, nameEn }) => ({ number, names: namesOf(number, [nameAr, nameEn]) })),
                ayahs: mushaf.surahs.flatMap(({ ayahs, basmalah, number }) => ayahs.map((ayah) => Ayah.make({ surah: number, number: ayah.number, text: ayah.render(render), basmalah: Option.fromNullOr(ayah.number === 1 ? basmalah : null).pipe(Option.map((span) => span.render(render))) }))),
                pages: mushaf.pages.map(({ lines }) =>
                    lines.map((line) => ({ text: print(line.start, line.end), ayahs: line.ayahs.map(({ surah, number, start, end }) => ({ reference: [surah.number, number] as const, start: start > line.start ? print(line.start, start).length + 1 : 0, end: print(line.start, Math.min(line.end, end)).length })) })),
                ),
            });
        }),
    });

    // --- [LOOKUPS]

    static readonly #rank = SearchMatcher.default.rank({ fields: { text: { value: ({ text }: Ayah) => fold(text), initials: false } } });
    readonly #ayahs = new Map(this.ayahs.map((ayah) => [ayah.reference.join(':'), ayah]));

    surah(name: string) {
        return lookup(this.surahs, { subject: 'surah', name, names: ({ names, number }) => Array.append(names, String(number)) });
    }

    ayah(reference: Ayah['reference']): Effect.Effect<Ayah, SearchError> {
        const query = reference.join(':');
        return Effect.fromOption(Option.fromUndefinedOr(this.#ayahs.get(query)), SearchError.from({ _tag: 'Missing' }, 'ayah text', { query }));
    }

    page(number: number) {
        return Effect.fromOption(Array.get(this.pages, number - 1), () => SearchError.of({ _tag: 'Missing' }, 'page', undefined, { query: String(number), candidates: this.pages.map((_, index) => String(index + 1)) })).pipe(
            Effect.map((lines) => ({
                text: lines.map(Struct.get('text')).join(' '),
                lines: Array.mapAccum(lines, 0, (start, { text, ayahs }) => {
                    const end = start + text.length;
                    return [end + 1, { text, start, end, ayahs: ayahs.map(Struct.evolve({ start: Number.sum(start), end: Number.sum(start) })) }] as const;
                })[1],
            })),
        );
    }

    search(text: string): readonly Ayah[] {
        return Corpus.#rank(this.ayahs, fold(text)).map(Struct.get('item'));
    }

    // --- [COUNTING]

    readonly #references = (part: (typeof PARTS)[number], number: number): Effect.Effect<readonly Ayah['reference'][], SearchError> =>
        Option.match(this.riwayah, {
            onNone: () => (part === 'surah' ? Effect.succeed(this.ayahs.filter(({ surah }) => surah === number).map(Struct.get('reference'))) : uncounted(part)()),
            onSome: (name) => {
                const data = getListsOfRiwaya(name);
                const quarters = data.meta.numRubAlHizbs / data.meta.numHizbs;
                return Effect.try({
                    try: () => (part === 'hizb' ? Array.range((number - 1) * quarters + 1, number * quarters).flatMap((quarter) => Array.fromIterable(ayahsInPart('rubAlHizb', quarter, data))) : Array.fromIterable(ayahsInPart(part, number, data))),
                    catch: () => SearchError.of({ _tag: 'Missing' }, `${part} in ${name}`, undefined, { query: String(number), candidates: (part === 'hizb' ? Array.range(1, data.meta.numHizbs) : (generatePartBlocks(part, data) ?? []).map((_, index) => index + 1)).map(String) }),
                });
            },
        });
    readonly #within = Effect.fnUntraced({ self: this }, function* (this: Corpus, { part, number, from = 1, to }: Omit<typeof Corpus.Selection.cases.Part.Type, '_tag'>) {
        const references = yield* this.#references(part, number);
        const places = references.map(([, ayah], index) => (part === 'surah' ? ayah : index + 1));
        const end = Option.getOrElse(Array.last(places), () => 0);
        const bounds = { minimum: from, maximum: to ?? end };
        const chosen = references.filter((_, index) => Number.between(places[index] ?? 0, bounds));
        return bounds.maximum > end || Array.isReadonlyArrayEmpty(chosen) ? yield* SearchError.of({ _tag: 'Missing' }, `ayah in ${part} ${number}`, undefined, { query: `${bounds.minimum}-${bounds.maximum}`, candidates: places.map(String) }) : chosen;
    });

    select(selection: typeof Corpus.Selection.Type) {
        return Corpus.Selection.match(selection, {
            Surah: ({ surah, ...bounds }) => Effect.flatMap(this.surah(surah), ({ number }) => this.#within({ part: 'surah', number, ...bounds })),
            Part: (part) => this.#within(part),
            Range: ({ from, to }) =>
                Effect.all([this.ayah(from), this.ayah(to)]).pipe(
                    Effect.andThen(Effect.forEach(Array.range(from[0], to[0]), (number) => this.#references('surah', number))),
                    Effect.map(flow(Array.flatten, Array.filter(Order.isBetween(referenceOrder)({ minimum: from, maximum: to })))),
                    Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => SearchError.of({ _tag: 'Missing' }, 'ayah in range', undefined, { query: `${from.join(':')}-${to.join(':')}` })),
                ),
        }).pipe(
            Effect.flatMap((references) =>
                Effect.mapError(
                    Effect.validate(references, (reference) => this.ayah(reference)),
                    (missing) => SearchError.of({ _tag: 'Missing' }, 'ayah text', undefined, { query: missing.map(Struct.get('query')).join(', ') }),
                ),
            ),
        );
    }

    readonly #placed = Effect.fnUntraced({ self: this }, function* (this: Corpus, reference: Ayah['reference']) {
        const riwayah = yield* Effect.fromOption(this.riwayah, uncounted('ayahs'));
        const held: [unknown, unknown] = [...(yield* this.ayah(reference)).reference];
        const data = getListsOfRiwaya(riwayah);
        checkValidSurahAyahPair(held, data);
        return { riwayah, data, held };
    });

    position(reference: Ayah['reference']): Effect.Effect<AyahMeta, SearchError> {
        return Effect.map(this.#placed(reference), ({ data, held }) => getAyahMeta(findAyahIdBySurah(...held, data), data));
    }

    convert(reference: Ayah['reference'], to: typeof Riwayah.Type): Effect.Effect<SurahAyahSegment, SearchError> {
        return Effect.map(this.#placed(reference), ({ riwayah, held }) => convertAyahSpan(...held, riwayah, to));
    }

    // --- [TEXT]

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
            const rows = Array.map(yield* this.select(selection), (ayah) => ({ ayah, marks: ayah.marks(digits) }));
            const covered = yield* covers(rows.flatMap(({ marks }) => marks).join(''));
            const lines = yield* Effect.forEach(rows, ({ ayah, marks }) =>
                Effect.fromOption(Array.findFirst(marks, covered), SearchError.from({ _tag: 'Missing' }, 'ayah mark covered by face', { query: String(ayah.number), candidates: marks })).pipe(Effect.map((mark) => [...(basmalah ? Option.toArray(ayah.basmalah) : []), `${ayah.text}\u{A0}${mark}`])),
            );
            return lines.flatMap(Array.map((line) => `${line}${separator}`)).join('');
        });
    }

    static readonly #annotations = Effect.tryPromise({ try: () => import('@quran.ws/tajwid-annotations', { with: { type: 'json' } }), catch: annotationsUnreadable }).pipe(
        Effect.flatMap(({ default: annotations }) => Effect.mapError(Schema.decodeUnknownEffect(Annotations)(annotations), annotationsUnreadable)),
        Effect.cached,
        Effect.runSync,
    );
    readonly #edition = Digest.Digest.use((digest) =>
        digest.digestHex(
            Digest.sha256,
            new TextEncoder().encode(
                Array.sort(this.ayahs, ayahOrder)
                    .map(({ reference, text }) => `${reference.join(':')}\u{0}${text}`)
                    .join('\u{1}'),
            ),
        ),
    ).pipe(Effect.cached, Effect.runSync);

    tajweed(reference: Ayah['reference']): Effect.Effect<readonly { readonly start: number; readonly end: number; readonly rule: string }[], SearchError | QuranError, Digest.Digest> {
        return Effect.gen({ self: this }, function* () {
            const key = reference.join(':');
            const [{ text }, { edition, ruleIds, spans }, actual] = yield* Effect.all([this.ayah(reference), Corpus.#annotations, this.#edition]);
            yield* actual === edition.sha256 ? Effect.void : QuranError.of({ _tag: 'Mismatched', expected: edition.sha256, actual }, `tajweed of edition ${edition.id}`);
            const offsets = Array.scan(Array.fromIterable(text), 0, (offset, point) => offset + point.length);
            return yield* Effect.forEach(spans[key] ?? [], ([start, finish, rule]) => Effect.fromOption(Option.all({ start: Array.get(offsets, start), end: Array.get(offsets, finish), rule: Array.get(ruleIds, rule) }), QuranError.from({ _tag: 'Unreadable' }, `tajweed span ${start}-${finish} of ${key}`)));
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const referenceOrder: Order.Order<Ayah['reference']> = Order.Tuple([Order.Number, Order.Number]);
const ayahOrder = Order.Struct({ surah: Order.Number, number: Order.Number });

const namesOf = (number: number, names: Array.NonEmptyReadonlyArray<string>) =>
    Array.dedupe(
        Array.appendAll(
            names,
            [surahNamesAr, surahNamesEn].flatMap((table) => Option.getOrElse(Array.get(table, number), Array.empty)),
        ),
    );

const uncounted = (subject: string) => SearchError.from({ _tag: 'Missing' }, `riwayah counting ${subject}`, { candidates: Riwayah.literals });

const formatBounds = ({ from, to }: typeof Bounds.Type) => (from === undefined && to === undefined ? '' : `:${from ?? 1}${from === to ? '' : `-${to ?? ''}`}`);

const decodeRows = <F extends Schema.Struct.Fields>(row: Schema.Struct<F>, text: string, columns: { readonly [K in keyof F]: string }) => Stream.make(text).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(row.pipe(Schema.encodeKeys(columns)))({ headers: true, ignoreEmptyLines: true })), Stream.runCollect);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Corpus };
