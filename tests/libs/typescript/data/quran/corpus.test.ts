import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { assert, it } from '@effect/vitest';
import annotations from '@quran.ws/tajwid-annotations' with { type: 'json' };
import { Digits } from '@rasm/format/digits';
import { Corpus } from '@rasm/quran/corpus';
import { QuranError } from '@rasm/quran/errors';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Option, Schema, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Rest = Schema.Record(Schema.String, Schema.Unknown);
const MushafJson = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ mushaf: Schema.StructWithRest(Schema.Struct({ key: Schema.String }), [Rest]), words: Schema.Array(Schema.String) }), [Rest]));

// --- [FIXTURES] ------------------------------------------------------------------------

const LATIN = Option.getOrUndefined(Digits.of('latn'));
const csv = (overrides: Partial<Extract<typeof Corpus.Source.Type, { readonly _tag: 'Csv' }>> = {}) =>
    Corpus.decode(
        Corpus.Source.cases.Csv.make({
            columns: { ayahs: { surah: 'chapter', number: 'verse', text: 'content' }, surahs: { number: 'chapter', name: 'title' } },
            surahs: 'chapter,title\n٢,Custom Two\n١,Custom One\n1,Duplicate',
            ayahs: 'chapter,verse,content\n٢,٢,Beta\n١,٣,Gamma\n۱,۱,Alpha\n١,١,Duplicate\n٢,١,"Line, with comma"\n\n',
            ...overrides,
        }),
    );
const hafs = Corpus.decode({ _tag: 'Mushaf' }).pipe(Effect.cached, Effect.runSync);
const edited = Effect.fnUntraced(function* (edit: (document: typeof MushafJson.Type) => typeof MushafJson.Type) {
    const json = yield* Effect.promise((signal) => readFile(new URL('./data/hafs.json', import.meta.resolve('@quran.ws/text')), { encoding: 'utf-8', signal }));
    return yield* Schema.encodeEffect(MushafJson)(edit(yield* Schema.decodeEffect(MushafJson)(json)));
});
const annotated = Effect.gen(function* () {
    yield* Effect.acquireRelease(
        Effect.sync(() => {
            vi.resetModules();
            return vi.doMock<unknown>(import('@quran.ws/tajwid-annotations', { with: { type: 'json' } }), () => ({
                default: {
                    edition: { id: 'test', sha256: createHash('sha256').update('1:1\0first\u{1}1:2\0A😀ب𞸀C\u{1}2:1\0last').digest('hex') },
                    ruleIds: ['ghunnah', 'qalqalah'],
                    spans: {
                        '1:1': [[0, 6, 0]],
                        '1:2': [
                            [1, 3, 0],
                            [3, 5, 1],
                        ],
                    },
                },
            }));
        }),
        (mock) =>
            Effect.sync(() => {
                mock[Symbol.dispose]();
                vi.resetModules();
            }),
    );
    const module = yield* Effect.promise(() => import('@rasm/quran/corpus'));
    return yield* Schema.decodeEffect(module.Corpus)({
        surahs: [
            { number: 2, names: ['Second'] },
            { number: 1, names: ['First'] },
        ],
        ayahs: [
            { surah: 2, number: 1, text: 'last' },
            { surah: 1, number: 2, text: 'A😀ب𞸀C' },
            { surah: 1, number: 1, text: 'first' },
        ],
        pages: [],
    });
});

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
        const json = yield* edited((document) => ({ ...document, words: ['edited', ...document.words.slice(1)] }));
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
        const json = yield* edited((document) => ({ ...document, mushaf: { ...document.mushaf, key: 'khalaf' } }));
        const failure = yield* Effect.flip(Corpus.decode({ _tag: 'Mushaf', json }));
        assert.instanceOf(failure, SearchError);
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, subject: 'mushaf key', query: 'khalaf' });
    }),
);

it.effect(
    'reads CSV under its own column names into ordered surahs and verses, the first of equal numbers winning',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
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
        const corpus = yield* csv();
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
    { riwayah: 'Hafs' as const, surah: 115, verse: 1, refused: '115' },
    { riwayah: 'Hafs' as const, surah: 1, verse: 8, refused: '1:8' },
    { riwayah: 'Warsh' as const, surah: 2, verse: 286, refused: '2:286' },
])(
    'refuses $refused, which $riwayah does not count',
    Effect.fnUntraced(function* ({ riwayah, surah, verse, refused }) {
        const failure = yield* Effect.flip(csv({ surahs: `chapter,title\n${surah},Title`, ayahs: `chapter,verse,content\n${surah},${verse},Text`, riwayah }));
        assert.instanceOf(failure, Schema.SchemaError);
        assert.include(failure.message, `${riwayah} counts no ${refused}`);
    }),
);

// --- [SELECTION]

it.effect(
    'spans each line of every printed page in its text, one space apart',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        const pages = yield* Effect.forEach(corpus.pages, (_, index) => corpus.page(index + 1));
        assert.deepStrictEqual(
            pages.map(({ text, lines }) => lines.map(({ start, end }) => text.slice(start, end))),
            corpus.pages.map((lines) => lines.map(({ text }) => text)),
        );
        assert.deepStrictEqual(
            pages.map(({ text, lines }) => Array.chunksOf([0, ...lines.flatMap(({ start, end }) => [start, end]), text.length], 2).map(([from, to]) => text.slice(from, to))),
            corpus.pages.map((lines) => ['', ...Array.replicate(' ', lines.length).slice(1), '']),
        );
    }),
);

it.effect(
    'places every verse of a printed line in the text of its page, a verse broken across lines on each',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        const { text, lines } = yield* corpus.page(604);
        const first = yield* corpus.ayah([112, 1]);
        const last = yield* corpus.ayah([114, 6]);
        const placed = lines.flatMap(({ ayahs }) => ayahs.map(({ reference, start, end }) => [reference.join(':'), text.slice(start, end)] as const));
        assert.deepStrictEqual(
            [placed[0], placed.at(-1)],
            [
                ['112:1', `${first.text} ۝١`],
                ['114:6', `${last.text} ۝٦`],
            ],
        );
        const printed = Array.groupBy(
            yield* Effect.forEach(corpus.pages, (_, index) => corpus.page(index + 1)).pipe(Effect.map((pages) => pages.flatMap((page) => page.lines.flatMap(({ ayahs }) => ayahs.map(({ reference, start, end }) => ({ key: reference.join(':'), text: page.text.slice(start, end) })))))),
            ({ key }) => key,
        );
        assert.deepStrictEqual(
            corpus.ayahs.filter(({ reference, number, text: held }) => printed[reference.join(':')]?.map((part) => part.text).join(' ') !== `${held} ۝${number.toLocaleString('ar-EG', { useGrouping: false })}`),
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
        const corpus = yield* csv();
        const failure = yield* Effect.flip(corpus.ayah([1, 2]));
        assert.deepInclude(failure, { subject: 'ayah text', reason: { _tag: 'Missing' }, query: '1:2' });
    }),
);

it.effect(
    'selects the verses a corpus of no riwayah holds between two numbers',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        const selected = yield* corpus.select({ _tag: 'Surah', surah: 'Custom One', from: 2, to: 3 });
        assert.deepStrictEqual(selected.map(Struct.pick(['number', 'text', 'basmalah'])), [{ number: 3, text: 'Gamma', basmalah: Option.none() }]);
    }),
);

it.effect.each([
    { from: 3, to: 1, problem: 'reversed' },
    { from: 1, to: 4, problem: 'past the last verse' },
    { from: 2, to: 2, problem: 'empty' },
])(
    'refuses the $problem bounds $from–$to of a surah holding verses 1 and 3',
    Effect.fnUntraced(function* ({ from, to }) {
        const corpus = yield* csv();
        const failure = yield* Effect.flip(corpus.select({ _tag: 'Surah', surah: '1', from, to }));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query: `${from}-${to}`, candidates: ['1', '3'] });
    }),
);

it.effect.each([
    { selected: { _tag: 'Surah' as const, surah: '2', from: 255, to: 256 }, name: 'verses of a surah', first: [2, 255] as const, last: [2, 256] as const, count: 2 },
    { selected: { _tag: 'Part' as const, part: 'hizb' as const, number: 2 }, name: 'a hizb', first: [2, 75] as const, last: [2, 141] as const, count: 67 },
    { selected: { _tag: 'Range' as const, from: [2, 285] as const, to: [3, 2] as const }, name: 'a range across surahs', first: [2, 285] as const, last: [3, 2] as const, count: 4 },
    { selected: { _tag: 'Part' as const, part: 'page' as const, number: 604, from: 4, to: 6 }, name: 'verses of a page across surahs', first: [112, 4] as const, last: [113, 2] as const, count: 3 },
])(
    'selects $name as $count verses from $first to $last',
    Effect.fnUntraced(function* ({ selected, first, last, count }) {
        const corpus = yield* hafs;
        const ayahs = yield* corpus.select(selected);
        assert.strictEqual(ayahs.length, count);
        assert.deepStrictEqual([ayahs[0], ayahs.at(-1)], [yield* corpus.ayah(first), yield* corpus.ayah(last)]);
    }),
);

it.effect.each([
    { selected: { _tag: 'Surah' as const, surah: '1', to: 8 }, query: '1-8', candidates: Array.range(1, 7) },
    { selected: { _tag: 'Part' as const, part: 'juz' as const, number: 31 }, query: '31', candidates: Array.range(1, 30) },
    { selected: { _tag: 'Range' as const, from: [3, 2] as const, to: [2, 285] as const }, query: '3:2-2:285', candidates: [] },
])(
    'refuses $query, past the last verse or division counted, or reversed',
    Effect.fnUntraced(function* ({ selected, query, candidates }) {
        const corpus = yield* hafs;
        const failure = yield* Effect.flip(corpus.select(selected));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query, candidates: candidates.map(String) });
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
        const corpus = yield* csv();
        const failure = yield* Effect.flip(corpus.select({ _tag: 'Part', part: 'juz', number: 1 }));
        assert.deepInclude(failure, { subject: 'riwayah counting juz', reason: { _tag: 'Missing' } });
    }),
);

it.effect.each([
    { typed: '112', first: [112, 1] as const, count: 4 },
    { typed: 'البقرة:٢٥٥', first: [2, 255] as const, count: 1 },
    { typed: '2:255-257', first: [2, 255] as const, count: 3 },
    { typed: 'Al-Baqarah:284-', first: [2, 284] as const, count: 3 },
    { typed: 'juz 30', first: [78, 1] as const, count: 564 },
    { typed: 'page 604:4-6', first: [112, 4] as const, count: 3 },
    { typed: '2:285-3:2', first: [2, 285] as const, count: 4 },
])(
    'selects $count verses by the typed selection $typed and writes it back',
    Effect.fnUntraced(function* ({ typed, first, count }) {
        const corpus = yield* hafs;
        const selected = yield* Schema.decodeEffect(Corpus.SelectionFromString)(typed);
        const ayahs = yield* corpus.select(selected);
        assert.deepStrictEqual([ayahs.length, ayahs[0]?.reference], [count, [...first]]);
        assert.strictEqual(yield* Schema.encodeEffect(Corpus.SelectionFromString)(selected), Digits.fold(typed));
    }),
);

it.effect.each([
    { typed: 'الحمد لله رب العالمين', verse: [1, 2] as const, rule: 'modern spelling without diacritics' },
    { typed: 'ٱللَّهُ ٱلصَّمَدُ', verse: [112, 2] as const, rule: 'the spelling of the mushaf' },
    { typed: 'الرحمن على العرش استوى', verse: [20, 5] as const, rule: 'words of a verse in their order' },
])(
    'finds verse $verse first for $typed, $rule',
    Effect.fnUntraced(function* ({ typed, verse }) {
        const corpus = yield* hafs;
        assert.deepStrictEqual(corpus.search(typed)[0]?.reference, [...verse]);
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
        const corpus = yield* csv();
        const failures = yield* Effect.all([Effect.flip(corpus.position([1, 1])), Effect.flip(corpus.convert([1, 1], 'Warsh'))]);
        assert.deepStrictEqual(failures.map(Struct.get('subject')), ['riwayah counting ayahs', 'riwayah counting ayahs']);
    }),
);

// --- [MARKS]

it.effect.each([
    { covered: ['۝٣', '﴿٣﴾'], digits: undefined, mark: '۝٣' },
    { covered: ['﴿٣﴾'], digits: undefined, mark: '﴿٣﴾' },
    { covered: ['﴿3﴾'], digits: LATIN, mark: '﴿3﴾' },
])(
    'marks a verse $mark in a face covering $covered',
    Effect.fnUntraced(function* ({ covered, digits, mark }) {
        const corpus = yield* csv();
        const text = yield* corpus.text({ _tag: 'Surah', surah: '1', from: 3 }, { digits, covers: (marks) => Effect.succeed((candidate) => marks.includes(candidate) && covered.includes(candidate)) });
        assert.strictEqual(text, `Gamma\u{A0}${mark}\n`);
    }),
);

it.effect(
    'refuses a verse neither of whose marks the face covers',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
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
                { surah: 2, number: 1, text: 'First', basmalah: 'Invocation' },
                { surah: 2, number: 2, text: 'Second' },
            ],
            pages: [],
        });
        assert.strictEqual(yield* corpus.text({ _tag: 'Surah', surah: '2' }), 'Invocation\nFirst\u{A0}۝١\nSecond\u{A0}۝٢\n');
        assert.strictEqual(yield* corpus.text({ _tag: 'Surah', surah: '2' }, { separator: ' ', digits: LATIN, basmalah: false }), 'First\u{A0}۝1 Second\u{A0}۝2 ');
    }),
);

// --- [TAJWEED]

it.effect.each([
    {
        reference: [1, 2] as const,
        spans: [
            { start: 1, end: 4, rule: 'ghunnah' },
            { start: 4, end: 7, rule: 'qalqalah' },
        ],
    },
    { reference: [2, 1] as const, spans: [] },
])(
    'reads UTF-16 tajweed spans for verse $reference',
    Effect.fnUntraced(function* ({ reference, spans }) {
        const corpus = yield* annotated;
        assert.deepStrictEqual(yield* corpus.tajweed(reference), spans);
    }, Effect.provide(Digest.layerWebCrypto)),
);

it.effect(
    'refuses a tajweed span that ends past its verse',
    Effect.fnUntraced(function* () {
        const corpus = yield* annotated;
        const failure = yield* Effect.flip(corpus.tajweed([1, 1]));
        assert.deepInclude(failure, { reason: { _tag: 'Unreadable' }, subject: 'tajweed span 0-6 of 1:1' });
    }, Effect.provide(Digest.layerWebCrypto)),
);

it.effect(
    'refuses tajweed annotations measured on another edition than the bundled text',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        const failure = yield* Effect.flip(corpus.tajweed([1, 1]));
        assert.instanceOf(failure, QuranError);
        assert.deepInclude(failure.reason, { _tag: 'Mismatched', expected: annotations.edition.sha256 });
    }, Effect.provide(Digest.layerWebCrypto)),
);
