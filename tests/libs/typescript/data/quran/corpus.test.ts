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

// --- [OPERATIONS] ----------------------------------------------------------------------

const selection = Schema.decodeSync(Corpus.Selection);

// --- [FIXTURES] ------------------------------------------------------------------------

const csv = (overrides: Partial<Extract<typeof Corpus.Source.Type, { readonly _tag: 'Csv' }>> = {}) =>
    Corpus.decode(
        Corpus.Source.cases.Csv.make({
            columns: { ayahs: { surah: 'chapter', number: 'verse', text: 'content' }, surahs: { number: 'chapter', name: 'title' } },
            surahs: 'chapter,title\n٢,Custom Two\n١,Custom One\n1,Duplicate',
            ayahs: 'chapter,verse,content\n٢,٢,Beta\n١,٣,Gamma\n۱,۱,Alpha\n١,١,Duplicate\n٢,١,"Line, with comma"\n\n',
            riwayah: Option.none(),
            ...overrides,
        }),
    );
const hafs = Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.none() })).pipe(Effect.cached, Effect.runSync);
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
                    edition: { sha256: createHash('sha256').update('1:1\0first\u{1}1:2\0A😀ب𞸀C\u{1}2:1\0last').digest('hex') },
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
            { number: 2, names: ['Second'], ayahs: [{ number: 1, text: 'last' }] },
            {
                number: 1,
                names: ['First'],
                ayahs: [
                    { number: 2, text: 'A😀ب𞸀C' },
                    { number: 1, text: 'first' },
                ],
            },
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
        assert.strictEqual(corpus.surahs.flatMap(({ ayahs }) => ayahs).length, 6236);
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
        const corpus = yield* Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.some(json), render: { marks: ['waqf'], lines: true } }));
        assert.strictEqual((yield* corpus.ayah([1, 1])).text.normalize(), 'edited ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ');
        assert.strictEqual((yield* corpus.ayah([2, 2])).text.normalize(), 'ذَٰلِكَ ٱلۡكِتَٰبُ لَا رَيۡبَۛ فِيهِۛ هُدࣰى\nلِّلۡمُتَّقِينَ');
        assert.strictEqual((yield* corpus.page(1)).lines[0].text.normalize(), 'edited ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ ۝١');
    }),
);

it.effect(
    'refuses a mushaf document that is no JSON and keeps the parse error',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.some('{malformed') })));
        assert.instanceOf(failure, QuranError);
        assert.deepInclude(failure, { reason: { _tag: 'Unreadable' }, subject: 'mushaf JSON' });
        assert.instanceOf(failure.cause, SyntaxError);
    }),
);

it.effect(
    'refuses a mushaf document of an unknown riwayah',
    Effect.fnUntraced(function* () {
        const json = yield* edited((document) => ({ ...document, mushaf: { ...document.mushaf, key: 'khalaf' } }));
        const failure = yield* Effect.flip(Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.some(json) })));
        assert.instanceOf(failure, SearchError);
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, subject: 'mushaf key', query: Option.some('khalaf') });
    }),
);

it.effect(
    'reads CSV under its own column names into ordered surahs and verses, the first of equal numbers winning',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        assert.deepStrictEqual(
            corpus.surahs.map(({ number, ayahs }) => ({ number, ayahs: ayahs.map((ayah) => [ayah.number, ayah.text]) })),
            [
                {
                    number: 1,
                    ayahs: [
                        [1, 'Alpha'],
                        [3, 'Gamma'],
                    ],
                },
                {
                    number: 2,
                    ayahs: [
                        [1, 'Line, with comma'],
                        [2, 'Beta'],
                    ],
                },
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
        assert.deepInclude(failure, { subject: 'surah', query: Option.some('3, 4') });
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
        const failure = yield* Effect.flip(csv({ surahs: `chapter,title\n${surah},Title`, ayahs: `chapter,verse,content\n${surah},${verse},Text`, riwayah: Option.some(riwayah) }));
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
            corpus.pages.map((lines) => [...lines]),
        );
        assert.deepStrictEqual(
            pages.map(({ text, lines }) => Array.chunksOf([0, ...lines.flatMap(({ start, end }) => [start, end]), text.length], 2).map(([from, to]) => text.slice(from, to))),
            corpus.pages.map((lines) => ['', ...Array.replicate(' ', lines.length).slice(1), '']),
        );
    }),
);

it.effect.each([0, 605])(
    'refuses page %d of 604',
    Effect.fnUntraced(function* (number) {
        const corpus = yield* hafs;
        const failure = yield* Effect.flip(corpus.page(number));
        assert.deepInclude(failure, { subject: 'page', reason: { _tag: 'Missing' }, query: Option.some(String(number)) });
    }),
);

it.effect(
    'refuses a verse the corpus lacks between two it holds',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        const failure = yield* Effect.flip(corpus.ayah([1, 2]));
        assert.deepInclude(failure, { subject: 'ayah text', reason: { _tag: 'Missing' }, query: Option.some('1:2') });
    }),
);

it.effect(
    'selects the verses a corpus of no riwayah holds between two numbers',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        const selected = yield* corpus.select(selection({ _tag: 'Surah', surah: 'Custom One', from: 2, to: 3 }));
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
        const failure = yield* Effect.flip(corpus.select(selection({ _tag: 'Surah', surah: '1', from, to })));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query: Option.some(`${from}-${to}`), candidates: ['1', '3'] });
    }),
);

it.effect.each([
    { selected: { _tag: 'Surah' as const, surah: '2', from: 255, to: 256 }, name: 'verses of a surah', first: [2, 255] as const, last: [2, 256] as const, count: 2 },
    { selected: { _tag: 'Part' as const, part: 'hizb' as const, number: 2 }, name: 'a hizb', first: [2, 75] as const, last: [2, 141] as const, count: 67 },
    { selected: { _tag: 'Part' as const, part: 'page' as const, number: 604, from: 4, to: 6 }, name: 'verses of a page across surahs', first: [112, 4] as const, last: [113, 2] as const, count: 3 },
])(
    'selects $name as $count verses from $first to $last',
    Effect.fnUntraced(function* ({ selected, first, last, count }) {
        const corpus = yield* hafs;
        const ayahs = yield* corpus.select(selection(selected));
        assert.strictEqual(ayahs.length, count);
        assert.deepStrictEqual([ayahs[0], ayahs.at(-1)], [yield* corpus.ayah([...first]), yield* corpus.ayah([...last])]);
    }),
);

it.effect.each([
    { selected: { _tag: 'Surah' as const, surah: '1', to: 8 }, query: '1-8', candidates: Array.range(1, 7) },
    { selected: { _tag: 'Part' as const, part: 'juz' as const, number: 31 }, query: '31', candidates: Array.range(1, 30) },
])(
    'refuses $query, past the last verse or division counted',
    Effect.fnUntraced(function* ({ selected, query, candidates }) {
        const corpus = yield* hafs;
        const failure = yield* Effect.flip(corpus.select(selection(selected)));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query: Option.some(query), candidates: candidates.map(String) });
    }),
);

it.effect(
    'names every verse of a division that the corpus lacks',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv({ riwayah: Option.some('Hafs') });
        const failure = yield* Effect.flip(corpus.select(selection({ _tag: 'Part', part: 'ruku', number: 1, from: 1, to: 5 })));
        assert.deepInclude(failure, { subject: 'ayah text', reason: { _tag: 'Missing' }, query: Option.some('1:2, 1:4, 1:5') });
    }),
);

it.effect(
    'refuses to select a division from a corpus of no riwayah',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        const failure = yield* Effect.flip(corpus.select(selection({ _tag: 'Part', part: 'juz', number: 1 })));
        assert.deepInclude(failure, { subject: 'riwayah counting juz', reason: { _tag: 'Missing' } });
    }),
);

// --- [MARKS]

it.effect.each([
    { covered: ['۝٣', '﴿٣﴾'], digits: Option.none<Digits>(), mark: '۝٣' },
    { covered: ['﴿٣﴾'], digits: Option.none<Digits>(), mark: '﴿٣﴾' },
    { covered: ['﴿3﴾'], digits: Digits.of('latn'), mark: '﴿3﴾' },
])(
    'marks a verse $mark in a face covering $covered',
    Effect.fnUntraced(function* ({ covered, digits, mark }) {
        const corpus = yield* csv();
        const text = yield* corpus.text(selection({ _tag: 'Surah', surah: '1', from: 3 }), { separator: '\n', digits, covers: (marks) => Effect.succeed((candidate) => marks.includes(candidate) && covered.includes(candidate)) });
        assert.strictEqual(text, `Gamma\u{A0}${mark}\n`);
    }),
);

it.effect(
    'refuses a verse neither of whose marks the face covers',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        const failure = yield* Effect.flip(corpus.text(selection({ _tag: 'Surah', surah: '1', from: 3 }), { separator: '\n', digits: Option.none(), covers: () => Effect.succeed(() => false) }));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query: Option.some('3'), candidates: ['۝٣', '﴿٣﴾'] });
    }),
);

it.effect(
    'writes the basmalah before the first verse as a line without a mark',
    Effect.fnUntraced(function* () {
        const corpus = yield* Schema.decodeEffect(Corpus)({
            surahs: [
                {
                    number: 2,
                    names: ['Second'],
                    ayahs: [
                        { number: 1, text: 'First', basmalah: 'Invocation' },
                        { number: 2, text: 'Second' },
                    ],
                },
            ],
            pages: [],
        });
        const text = yield* corpus.text(selection({ _tag: 'Surah', surah: '2' }), { separator: '\n', digits: Digits.of('latn'), covers: () => Effect.succeed(() => true) });
        assert.strictEqual(text, 'Invocation\nFirst\u{A0}۝1\nSecond\u{A0}۝2\n');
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
        assert.deepStrictEqual(yield* corpus.tajweed([...reference]), spans);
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
