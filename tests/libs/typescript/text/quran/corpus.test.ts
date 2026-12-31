import { readFile } from 'node:fs/promises';
import { assert, it } from '@effect/vitest';
import { Mushaf } from '@quran.ws/text';
import { Digits } from '@rasm/intl/digits';
import { Corpus } from '@rasm/quran/corpus';
import { QuranError } from '@rasm/quran/errors';
import { SearchError } from '@rasm/search/errors';
import { Arbitrary, Array, Effect, Option, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const LATIN = Option.getOrUndefined(Digits.of('latn'));

// --- [TYPES] ---------------------------------------------------------------------------

const Rest = Schema.Record(Schema.String, Schema.Unknown);

const MushafJson = Schema.fromJsonString(
    Schema.StructWithRest(Schema.Struct({ mushaf: Schema.StructWithRest(Schema.Struct({ key: Schema.String }), [Rest]), words: Schema.Array(Schema.String), ayah_starts: Schema.Array(Schema.Int), surahs: Schema.Array(Schema.StructWithRest(Schema.Struct({ ayah_count: Schema.Int, first_ayah: Schema.Int }), [Rest])) }), [
        Rest,
    ]),
);

const Numbered = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 604 }));

// --- [FIXTURES] ------------------------------------------------------------------------

const csv = (overrides: Partial<typeof Corpus.Source.cases.Csv.Type>) =>
    Corpus.decode(
        Corpus.Source.cases.Csv.make({
            columns: { ayahs: { surah: 'chapter', number: 'verse', text: 'content' }, surahs: { number: 'chapter', name: 'title' } },
            surahs: 'chapter,title\n٢,Custom Two\n١,Custom One\n1,Duplicate',
            ayahs: 'chapter,verse,content\n٢,٢,Beta\n١,٣,Gamma\n۱,۱,Alpha\n١,١,Duplicate\n٢,١,"Line, with comma"\n\n',
            ...overrides,
        }),
    );

const custom = csv({}).pipe(Effect.cached, Effect.runSync);
const hafs = Corpus.decode({ _tag: 'Mushaf' }).pipe(Effect.cached, Effect.runSync);
const withoutPages = Corpus.decode({ _tag: 'Mushaf', pages: false }).pipe(Effect.cached, Effect.runSync);

const printed = hafs.pipe(
    Effect.flatMap((corpus) => Effect.forEach(corpus.pages, (_, index) => corpus.page(index + 1))),
    Effect.cached,
    Effect.runSync,
);

const source = Effect.promise((signal) => readFile(new URL('./data/hafs.json', import.meta.resolve('@quran.ws/text')), { encoding: 'utf-8', signal })).pipe(Effect.flatMap(Schema.decodeEffect(MushafJson)), Effect.cached, Effect.runSync);
const encodeMushaf = Schema.encodeEffect(MushafJson);
const editMushaf = (edit: (document: typeof MushafJson.Type) => typeof MushafJson.Type) => Effect.flatMap(source, (document) => encodeMushaf(edit(document)));

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DECODING]

it.effect(
    'holds every surah, verse, and printed page of the bundled Hafs mushaf',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        assert.deepStrictEqual(corpus.riwayah, Option.some('Hafs'));
        assert.deepStrictEqual(
            corpus.surahs.map(({ number }) => number),
            Array.range(1, 114),
        );
        assert.strictEqual(corpus.ayahs.length, 6236);
        assert.strictEqual(corpus.pages.length, 604);
        assert.strictEqual((yield* corpus.ayah([1, 1])).text.normalize(), 'بِسۡمِ ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ');
        assert.strictEqual((yield* corpus.ayah([114, 6])).text.normalize(), 'مِنَ ٱلۡجِنَّةِ وَٱلنَّاسِ');
    }),
);

it.effect.each(['البقرة', 'Al-Baqarah', '2'])(
    'finds the second surah by %s',
    Effect.fnUntraced(function* (query) {
        const corpus = yield* hafs;
        assert.strictEqual((yield* corpus.surah(query)).number, 2);
    }),
);

it.effect(
    'reads a supplied mushaf document with the pause marks and line breaks asked for',
    Effect.fnUntraced(function* () {
        const json = yield* editMushaf((document) => ({ ...document, words: ['edited', ...document.words.slice(1)] }));
        const corpus = yield* Corpus.decode({ _tag: 'Mushaf', json, render: { marks: ['waqf'], lines: true } });
        assert.strictEqual((yield* corpus.ayah([1, 1])).text.normalize(), 'edited ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ');
        assert.strictEqual((yield* corpus.ayah([2, 2])).text.normalize(), 'ذَٰلِكَ ٱلۡكِتَٰبُ لَا رَيۡبَۛ فِيهِۛ هُدࣰى\nلِّلۡمُتَّقِينَ');
        assert.strictEqual((yield* corpus.page(1)).lines[0]?.text.normalize(), 'edited ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ ۝١');
    }),
);

it.effect(
    'refuses a mushaf document that is no JSON and keeps the parse error',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Corpus.decode({ _tag: 'Mushaf', json: '{malformed' }));
        assert.instanceOf(failure, QuranError);
        assert.deepInclude(failure, { reason: { _tag: 'Unreadable' }, subject: 'mushaf JSON' });
        assert.instanceOf(failure.cause, SyntaxError);
    }),
);

it.effect(
    'refuses a mushaf document of an unknown riwayah',
    Effect.fnUntraced(function* () {
        const json = yield* editMushaf((document) => ({ ...document, mushaf: { ...document.mushaf, key: 'khalaf' } }));
        const failure = yield* Effect.flip(Corpus.decode({ _tag: 'Mushaf', json }));
        assert.instanceOf(failure, SearchError);
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, subject: 'mushaf key', query: 'khalaf' });
    }),
);

it.effect(
    'reads CSV under its own column names into ordered surahs and verses, the first of equal numbers winning',
    Effect.fnUntraced(function* () {
        const corpus = yield* custom;
        assert.deepStrictEqual(
            corpus.surahs.map(({ number, names }) => [number, names[0]]),
            [
                [1, 'Custom One'],
                [2, 'Custom Two'],
            ],
        );
        assert.deepStrictEqual(
            corpus.ayahs.map(({ reference, text }) => [...reference, text]),
            [
                [1, 1, 'Alpha'],
                [1, 3, 'Gamma'],
                [2, 1, 'Line, with comma'],
                [2, 2, 'Beta'],
            ],
        );
    }),
);

it.effect.each(['Custom Two', 'البقرة'])(
    'finds a surah read from CSV by %s, its own or its usual name',
    Effect.fnUntraced(function* (query) {
        const corpus = yield* custom;
        assert.strictEqual((yield* corpus.surah(query)).number, 2);
    }),
);

it.effect(
    'refuses CSV verses of surahs the file does not list, naming all of them',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(csv({ ayahs: 'chapter,verse,content\n3,1,Third\n4,1,Fourth' }));
        assert.instanceOf(failure, SearchError);
        assert.deepInclude(failure, { subject: 'surah', query: '3, 4' });
        assert.sameMembers([...failure.candidates], ['1', '2']);
    }),
);

it.effect.each([
    { riwayah: 'Hafs' as const, surah: 115, verse: 1, uncounted: '115' },
    { riwayah: 'Hafs' as const, surah: 1, verse: 8, uncounted: '1:8' },
    { riwayah: 'Warsh' as const, surah: 2, verse: 286, uncounted: '2:286' },
])(
    'refuses $uncounted, which $riwayah does not count',
    Effect.fnUntraced(function* ({ riwayah, surah, verse, uncounted }) {
        const failure = yield* Effect.flip(csv({ surahs: `chapter,title\n${surah},Title`, ayahs: `chapter,verse,content\n${surah},${verse},Text`, riwayah }));
        assert.instanceOf(failure, Schema.SchemaError);
        assert.include(failure.message, `${riwayah} counts no ${uncounted}`);
    }),
);

it.effect(
    'names and finds surahs in the languages asked for, the first of them leading',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv({ languages: ['fr', 'tr'] });
        assert.strictEqual((yield* corpus.surah('La vache')).number, 2);
        assert.include((yield* corpus.surah('Bakara')).names, 'Custom Two');
        assert.notStrictEqual((yield* corpus.surah('2')).names[0], 'Custom Two');
    }),
);

it.effect(
    'opens the mushaf without its pages, with the face it is set in and its modern spelling word for word',
    Effect.fnUntraced(function* () {
        const corpus = yield* withoutPages;
        const url = Option.getOrThrow(corpus.font).url ?? '';
        assert.strictEqual((yield* Effect.promise((signal) => readFile(new URL(url), { signal }))).readUInt32BE(0), 0x00_01_00_00);
        assert.deepStrictEqual((yield* corpus.ayah([1, 2])).modern, Option.some(['الحمد', 'لله', 'رب', 'العالمين']));
        assert.deepStrictEqual(
            corpus.ayahs.filter(({ modern, text }) => Option.getOrUndefined(modern)?.length !== text.split(' ').length),
            [],
        );
        assert.deepInclude(yield* Effect.flip(corpus.page(1)), { subject: 'page', reason: { _tag: 'Missing' } });
    }),
);

// --- [LOOKUPS]

it.effect(
    'prints every line of every page as the mushaf package does, one space apart in the text of the page',
    Effect.fnUntraced(function* () {
        const [pages, mushaf] = yield* Effect.all([printed, Effect.promise(() => Mushaf.hafs())]);
        const printedLines = mushaf.pages.map(({ lines }) => lines.map((line) => line.render({ ayahMarks: true })));
        assert.deepStrictEqual(
            pages.map(({ lines }) => lines.map(({ text }) => text)),
            printedLines,
        );
        assert.deepStrictEqual(
            pages.map(({ text, lines }) => [text, lines.map(({ start, end }) => text.slice(start, end))]),
            printedLines.map((lines) => [lines.join(' '), lines]),
        );
    }),
);

it.effect(
    'keeps an unnumbered basmalah apart from the first verse, in the text and on its page',
    Effect.fnUntraced(function* () {
        const json = yield* editMushaf(({ ayah_starts, surahs: [first, ...others], ...document }) => ({ ...document, ayah_starts: ayah_starts.slice(1), surahs: [{ ...first, ayah_count: 6, first_ayah: 0 }, ...others.map((surah) => ({ ...surah, first_ayah: surah.first_ayah - 1 }))] }));
        const corpus = yield* Corpus.decode({ _tag: 'Mushaf', json });
        const { text, lines } = yield* corpus.page(1);
        assert.deepStrictEqual(
            lines.slice(0, 2).map(({ start, ayahs }) => [start, ayahs.map((ayah) => [...ayah.reference, text.slice(ayah.start, ayah.end).normalize()].join(':'))]),
            [
                [0, []],
                [39, ['1:1:ٱلۡحَمۡدُ لِلَّهِ رَبِّ ٱلۡعَٰلَمِينَ ۝١']],
            ],
        );
        assert.strictEqual((yield* corpus.text({ _tag: 'Surah', surah: '1', to: 1 })).normalize(), 'بِسۡمِ ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ\nٱلۡحَمۡدُ لِلَّهِ رَبِّ ٱلۡعَٰلَمِينَ\u{A0}۝١');
    }),
);

it.effect(
    'places every verse of a printed line in the text of its page, a verse broken across lines on each',
    Effect.fnUntraced(function* () {
        const [corpus, pages] = yield* Effect.all([hafs, printed]);
        const first = yield* corpus.ayah([112, 1]);
        const last = yield* corpus.ayah([114, 6]);
        const parts = ({ text, lines }: (typeof pages)[number]) => lines.flatMap(({ ayahs }) => ayahs.map(({ reference, start, end }) => [reference.join(':'), text.slice(start, end)] as const));
        const positionedAyahs = parts(yield* corpus.page(604));
        assert.deepStrictEqual(
            [positionedAyahs[0], positionedAyahs.at(-1)],
            [
                ['112:1', `${first.text} ۝١`],
                ['114:6', `${last.text} ۝٦`],
            ],
        );
        const printedAyahs = Array.groupBy(pages.flatMap(parts), ([key]) => key);
        assert.deepStrictEqual(
            corpus.ayahs.filter(({ reference, text: verse }) => printedAyahs[reference.join(':')]?.map(([, text]) => text).join(' ') !== `${verse} ۝${reference[1].toLocaleString('ar-EG', { useGrouping: false })}`),
            [],
        );
    }),
);

it.effect.each([0, 605])(
    'refuses page %d of 604',
    Effect.fnUntraced(function* (number) {
        const corpus = yield* hafs;
        const failure = yield* Effect.flip(corpus.page(number));
        assert.deepInclude(failure, { subject: 'page', reason: { _tag: 'Missing' }, query: String(number) });
    }),
);

it.effect(
    'refuses a verse the corpus lacks between two it holds',
    Effect.fnUntraced(function* () {
        const corpus = yield* custom;
        const failure = yield* Effect.flip(corpus.ayah([1, 2]));
        assert.deepInclude(failure, { subject: 'ayah text', reason: { _tag: 'Missing' }, query: '1:2' });
    }),
);

it.effect.each([
    { input: 'الحمد لله رب العالمين', verse: [1, 2] as const, rule: 'modern spelling without diacritics' },
    { input: 'ٱللَّهُ ٱلصَّمَدُ', verse: [112, 2] as const, rule: 'the spelling of the mushaf' },
    { input: 'الرحمن على العرش استوى', verse: [20, 5] as const, rule: 'words of a verse in their order' },
])(
    'finds verse $verse first for $input, $rule',
    Effect.fnUntraced(function* ({ input, verse }) {
        const corpus = yield* hafs;
        assert.deepStrictEqual(corpus.search(input)[0]?.ayah.reference, [...verse]);
    }),
);

it.effect.prop(
    'finds a verse by any words of it in either spelling, and marks those words in its text',
    { ayahIndex: Schema.Natural, from: Schema.Natural, length: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 4 })), modern: Schema.Boolean },
    Effect.fnUntraced(function* ({ ayahIndex, from, length, modern }) {
        const corpus = yield* hafs;
        const ayah = Array.getUnsafe(corpus.ayahs, ayahIndex % corpus.ayahs.length);
        const words = ayah.text.split(' ');
        const start = from % words.length;
        const searchedWords = modern ? Option.getOrElse(ayah.modern, () => words) : words;
        const match = corpus.search(searchedWords.slice(start, start + length).join(' ')).find((result) => result.ayah === ayah);
        const highlightedWords = match?.ranges().map(([first, last]) => ayah.text.slice(first, last)) ?? [];
        assert.deepStrictEqual(
            words.slice(start, start + length).filter((word) => !highlightedWords.some((text) => text.includes(word) || word.includes(text))),
            [],
        );
    }),
    { arbitrary: { runs: 40 } },
);

// --- [SELECTION]

it.effect(
    'selects the verses a corpus of no riwayah holds between two numbers',
    Effect.fnUntraced(function* () {
        const corpus = yield* custom;
        const selectedAyahs = yield* corpus.select({ _tag: 'Surah', surah: 'Custom One', from: 2, to: 3 });
        assert.deepStrictEqual(selectedAyahs.map(Struct.pick(['reference', 'text', 'basmalah'])), [{ reference: [1, 3], text: 'Gamma', basmalah: Option.none() }]);
    }),
);

it.effect.each([
    { from: 3, to: 1, problem: 'reversed' },
    { from: 1, to: 4, problem: 'past the last verse' },
    { from: 2, to: 2, problem: 'empty' },
])(
    'refuses the $problem bounds $from–$to of a surah holding verses 1 and 3',
    Effect.fnUntraced(function* ({ from, to }) {
        const corpus = yield* custom;
        const failure = yield* Effect.flip(corpus.select({ _tag: 'Surah', surah: '1', from, to }));
        assert.deepInclude(failure, { subject: 'ayah', reason: { _tag: 'Missing' }, candidates: ['1:1', '1:3'] });
    }),
);

it.effect.each([
    { selection: { _tag: 'Surah' as const, surah: '2', from: 255, to: 256 }, name: 'verses of a surah', first: [2, 255] as const, last: [2, 256] as const, count: 2 },
    { selection: { _tag: 'Part' as const, part: 'hizb' as const, number: 2 }, name: 'a hizb', first: [2, 75] as const, last: [2, 141] as const, count: 67 },
    { selection: { _tag: 'Range' as const, from: [2, 285] as const, to: [3, 2] as const }, name: 'a range across surahs', first: [2, 285] as const, last: [3, 2] as const, count: 4 },
    { selection: { _tag: 'Part' as const, part: 'page' as const, number: 604, from: 4, to: 6 }, name: 'verses of a page across surahs', first: [112, 4] as const, last: [113, 2] as const, count: 3 },
])(
    'selects $name as $count verses from $first to $last',
    Effect.fnUntraced(function* ({ selection, first, last, count }) {
        const corpus = yield* hafs;
        const ayahs = yield* corpus.select(selection);
        assert.strictEqual(ayahs.length, count);
        assert.deepStrictEqual([ayahs[0], ayahs.at(-1)], [yield* corpus.ayah(first), yield* corpus.ayah(last)]);
    }),
);

it.effect.each([
    { selection: { _tag: 'Surah' as const, surah: '1', to: 8 }, query: '1:1-8', candidates: Array.makeBy(7, (index) => `1:${index + 1}`) },
    { selection: { _tag: 'Part' as const, part: 'juz' as const, number: 31 }, query: '31', candidates: Array.makeBy(30, (index) => `${index + 1}`) },
    { selection: { _tag: 'Range' as const, from: [114, 2] as const, to: [113, 5] as const }, query: '114:2-113:5', candidates: Array.makeBy(6, (index) => `114:${index + 1}`) },
])(
    'refuses $query, past the last verse or division counted, or reversed',
    Effect.fnUntraced(function* ({ selection, query, candidates }) {
        const corpus = yield* hafs;
        const failure = yield* Effect.flip(corpus.select(selection));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query, candidates });
    }),
);

it.effect(
    'names every verse of a division that the corpus lacks',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv({ riwayah: 'Hafs' });
        const failure = yield* Effect.flip(corpus.select({ _tag: 'Part', part: 'ruku', number: 1, from: 1, to: 5 }));
        assert.deepInclude(failure, { subject: 'ayah text', reason: { _tag: 'Missing' }, query: '1:2, 1:4, 1:5' });
    }),
);

it.effect(
    'refuses to select a division from a corpus of no riwayah',
    Effect.fnUntraced(function* () {
        const corpus = yield* custom;
        const failure = yield* Effect.flip(corpus.select({ _tag: 'Part', part: 'juz', number: 1 }));
        assert.deepInclude(failure, { subject: 'riwayah counting juz', reason: { _tag: 'Missing' } });
    }),
);

it.effect.each([
    { input: '112', first: [112, 1] as const, count: 4 },
    { input: 'البقرة ٢٥٥', first: [2, 255] as const, count: 1 },
    { input: 'Al-Baqarah:284-', first: [2, 284] as const, count: 3 },
    { input: 'JUZ30', first: [78, 1] as const, count: 564 },
    { input: 'page 604 : 4 – 6', first: [112, 4] as const, count: 3 },
    { input: '2:285-3:2', first: [2, 285] as const, count: 4 },
])(
    'selects $count verses from $first by the typed selection $input',
    Effect.fnUntraced(function* ({ input, first, count }) {
        const corpus = yield* hafs;
        const ayahs = yield* corpus.select(yield* Schema.decodeEffect(Corpus.SelectionFromString)(input));
        assert.deepStrictEqual([ayahs.length, ayahs[0]?.reference], [count, [...first]]);
    }),
);

it.effect.prop(
    'reads a selection back however a person spaces, cases and numbers it',
    {
        head: Arbitrary.schema(Schema.Union([Schema.Struct({ part: Schema.Literals(['juz', 'hizb', 'rubAlHizb', 'page', 'manzil', 'ruku', 'surah']), number: Numbered }), Schema.Struct({ surah: Schema.Literals(['2', 'Al-Baqarah', 'البقرة', 'Âl-i İmrân']) })])),
        bounds: Arbitrary.schema(Schema.Union([Schema.Tuple([]), Schema.Tuple([Numbered]), Schema.Tuple([Numbered, Schema.Undefined]), Schema.Tuple([Numbered, Numbered])])),
        blanks: Arbitrary.array(Arbitrary.schema(Schema.Literals(['', ' ', '\u{A0}', '  '])), { minLength: 7, maxLength: 7 }),
        dash: Arbitrary.schema(Schema.Literals(['-', '–'])),
        upper: Schema.Boolean,
        digits: Arbitrary.schema(Schema.Literals(['latn', 'arab', 'arabext'])),
    },
    Effect.fnUntraced(function* ({ head, bounds: [from, ...rest], blanks: [outerBlank, partBlank, ...boundBlanks], dash, upper, digits }) {
        const isOpen = rest.length > 0;
        const to = isOpen ? rest[0] : from;
        const [start, middle, afterColon, beforeDash, afterDash] = boundBlanks;
        const label = 'surah' in head ? head.surah : `${upper ? head.part.toUpperCase() : head.part}${partBlank}${head.number}`;
        const input = [outerBlank, label, ...(from === undefined ? [] : [start, ':', middle, afterColon, from]), ...(isOpen ? [beforeDash, dash, afterDash, to ?? ''] : []), outerBlank].join('');
        const localizedInput = Option.match(Digits.of(digits), { onNone: () => input, onSome: (system) => system.format(input) });
        const expected = 'surah' in head ? { _tag: 'Surah' as const, ...head, from, to } : { _tag: 'Part' as const, ...head, from, to };
        const decoded = yield* Schema.decodeEffect(Corpus.SelectionFromString)(localizedInput);
        assert.deepStrictEqual(decoded, expected);
        assert.deepStrictEqual(yield* Schema.decodeEffect(Corpus.SelectionFromString)(yield* Schema.encodeEffect(Corpus.SelectionFromString)(decoded)), expected);
    }),
);

// --- [COUNTING]

it.effect.each([
    { verse: [2, 255] as const, position: { juz: 3, hizbId: 5, rubAlHizbId: 17, page: 42, ruku: 35, isSajdahAyah: false } },
    { verse: [32, 15] as const, position: { juz: 21, hizbId: 42, rubAlHizbId: 166, page: 416, ruku: 359, isSajdahAyah: true } },
])(
    'places verse $verse in every division of its riwayah',
    Effect.fnUntraced(function* ({ verse, position }) {
        const corpus = yield* hafs;
        assert.deepStrictEqual(Struct.pick(yield* corpus.position(verse), Struct.keys(position)), position);
    }),
);

it.effect(
    'places a verse by the count of its own riwayah, whether the corpus holds its text or not',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv({ riwayah: 'Warsh' });
        assert.deepInclude(yield* corpus.position([2, 285]), { surah: 2, ayah: 285, isEndOfSurah: true });
        assert.deepStrictEqual<unknown>(yield* corpus.convert([2, 1], 'Hafs'), [2, [1, 2]]);
        assert.deepInclude(yield* Effect.flip(corpus.position([2, 286])), { subject: 'ayah in Warsh', reason: { _tag: 'Missing' }, query: '2:286' });
    }),
);

it.effect.each([
    { verse: [1, 1] as const, warsh: [1, 1] },
    { verse: [2, 255] as const, warsh: [2, [253, 254]] },
])(
    'numbers verse $verse of Hafs as Warsh counts it',
    Effect.fnUntraced(function* ({ verse, warsh }) {
        const corpus = yield* hafs;
        assert.deepStrictEqual<unknown>(yield* corpus.convert(verse, 'Warsh'), warsh);
    }),
);

it.effect(
    'refuses to place or convert a verse of a corpus of no riwayah',
    Effect.fnUntraced(function* () {
        const corpus = yield* custom;
        const failures = yield* Effect.all([Effect.flip(corpus.position([1, 1])), Effect.flip(corpus.convert([1, 1], 'Warsh'))]);
        assert.deepStrictEqual(failures.map(Struct.get('subject')), ['riwayah counting ayahs', 'riwayah counting ayahs']);
    }),
);

// --- [MARKS]

it.effect.each([
    { coveredMarks: ['۝٣', '﴿٣﴾'], digits: undefined, mark: '۝٣' },
    { coveredMarks: ['﴿٣﴾'], digits: undefined, mark: '﴿٣﴾' },
    { coveredMarks: ['﴿3﴾'], digits: LATIN, mark: '﴿3﴾' },
])(
    'marks a verse $mark in a face covering $coveredMarks',
    Effect.fnUntraced(function* ({ coveredMarks, digits, mark }) {
        const corpus = yield* custom;
        const text = yield* corpus.text({ _tag: 'Surah', surah: '1', from: 3 }, { digits, covers: (marks) => Effect.succeed((candidate) => marks.includes(candidate) && coveredMarks.includes(candidate)) });
        assert.strictEqual(text, `Gamma\u{A0}${mark}`);
    }),
);

it.effect(
    'refuses a verse neither of whose marks the face covers',
    Effect.fnUntraced(function* () {
        const corpus = yield* custom;
        const failure = yield* Effect.flip(corpus.text({ _tag: 'Surah', surah: '1', from: 3 }, { covers: () => Effect.succeed(() => false) }));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query: '3', candidates: ['۝٣', '﴿٣﴾'] });
    }),
);

it.effect(
    'writes the basmalah before the first verse as a line without a mark, or leaves it out',
    Effect.fnUntraced(function* () {
        const corpus = yield* Schema.decodeEffect(Corpus)({
            surahs: [{ number: 2, names: ['Second'] }],
            ayahs: [
                { reference: [2, 1], text: 'First', basmalah: 'Invocation' },
                { reference: [2, 2], text: 'Second' },
            ],
            pages: [],
        });
        assert.strictEqual(yield* corpus.text({ _tag: 'Surah', surah: '2' }), 'Invocation\nFirst\u{A0}۝١\nSecond\u{A0}۝٢');
        assert.strictEqual(yield* corpus.text({ _tag: 'Surah', surah: '2' }, { separator: ' ', digits: LATIN, basmalah: false }), 'First\u{A0}۝1 Second\u{A0}۝2');
    }),
);

// --- [TAJWEED]

it.effect(
    'finds a ruling in the text of a verse, with the letters it is on and its name',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        const { text } = yield* corpus.ayah([112, 1]);
        const [ruling, ...otherRulings] = yield* corpus.tajweed([112, 1], { only: ['qalqalah'] });
        assert.deepStrictEqual(otherRulings, []);
        assert.deepInclude(ruling, { ruleId: 'qalqalah-kubra.1', topicId: 'qalqalah', label: { ar: 'القلقلة الكبرى' } });
        assert.deepStrictEqual([text.slice(ruling?.start, ruling?.end), text.slice(ruling?.focusStart, ruling?.focusEnd)], ['دٌ', 'د']);
    }),
);

it.effect(
    'finds the same rulings on the same letters whether the text shows its pauses and line breaks or not',
    Effect.fnUntraced(function* () {
        const [plain, marked] = yield* Effect.all([withoutPages, Corpus.decode({ _tag: 'Mushaf', render: { marks: true, lines: true }, pages: false })]);
        const rulings = Effect.fnUntraced(function* (corpus: Corpus) {
            const { text } = yield* corpus.ayah([2, 255]);
            return (yield* corpus.tajweed([2, 255])).map(({ ruleId, focusStart, focusEnd }) => [ruleId, text.slice(focusStart, focusEnd).replaceAll(/[\s\u{6D6}-\u{6DC}]/gv, '')]);
        });
        const [plainRulings, markedRulings] = yield* Effect.all([rulings(plain), rulings(marked)]);
        assert.lengthOf(plainRulings, 91);
        assert.sameDeepMembers(markedRulings, plainRulings);
    }),
);

it.effect(
    'colors a verse in one layer as a scheme does, each letter once and by the class that ranks first',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        const label = { ar: '' };
        const spans = yield* corpus.tajweed([112, 1], {
            scheme: {
                id: 'two',
                name: label,
                shortName: label,
                riwayah: 'hafs',
                corpusVersion: '',
                source: '',
                printed: [],
                uncoloured: [],
                classes: [
                    { id: 'echo', label, color: '#00f', priority: 1, hukums: ['qalqalah-kubra'] },
                    { id: 'all', label, color: '#ccc', priority: 2, hukums: ['qalqalah-kubra'], target: 'span' },
                ],
            },
        });
        const { text } = yield* corpus.ayah([112, 1]);
        assert.deepStrictEqual(
            spans.map(({ start, end, classId, color, label: name }) => [text.slice(start, end), classId, color, name?.ar]),
            [['دٌ', 'echo', '#00f', 'القلقلة الكبرى']],
        );
    }),
);

it.effect.each([{ riwayah: undefined }, { riwayah: 'Warsh' as const }])(
    'refuses the tajweed of a corpus of riwayah $riwayah, whose recitation the rules leave out',
    Effect.fnUntraced(function* ({ riwayah }) {
        const corpus = yield* csv({ riwayah });
        const failure = yield* Effect.flip(corpus.tajweed([1, 1]));
        assert.deepInclude(failure, { subject: 'riwayah with tajweed rules', reason: { _tag: 'Missing' }, query: riwayah, candidates: ['Hafs'] });
    }),
);
