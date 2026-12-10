import { readFile } from 'node:fs/promises';
import { assert, it } from '@effect/vitest';
import { Digits } from '@rasm/format/digits';
import { Corpus } from '@rasm/quran/corpus';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Option, Schema } from 'effect';
import { Digest } from 'effect/crypto';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SOURCE = {
    columns: { ayahs: { surah: 'chapter', number: 'verse', text: 'content' }, surahs: { number: 'chapter', name: 'title' } },
    surahs: 'chapter,title\n٢,Custom Two\n١,Custom One\n1,Duplicate',
    ayahs: 'chapter,verse,content\n٢,٢,Beta\n١,٣,Gamma\n۱,۱,Alpha\n١,١,Duplicate\n٢,١,"Line, with comma"\n\n',
} as const;
const EDITION = '772485128baa6cae7da074a73447470a3b0937af3203f0e0600cd5c44b6ba15b';

// --- [OPERATIONS] ----------------------------------------------------------------------

const csv = (overrides: Partial<Extract<typeof Corpus.Source.Type, { readonly _tag: 'Csv' }>> = {}) => Corpus.decode(Corpus.Source.cases.Csv.make({ ...SOURCE, riwayah: Option.none(), ...overrides }));
const hafs = Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.none() }));
const select = Schema.decodeUnknownSync(Corpus.Selection);
const tajweedSource = (text: string) =>
    ({
        surahs: [
            { number: 2, names: ['Second'], ayahs: [{ number: 1, text: 'last' }] },
            {
                number: 1,
                names: ['First'],
                ayahs: [
                    { number: 2, text },
                    { number: 1, text: 'first' },
                ],
            },
        ],
        pages: [],
    }) satisfies typeof Corpus.Encoded;

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'decodes the bundled Hafs edition with all chapters, numbered verses and printed pages',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        assert.deepStrictEqual(corpus.riwayah, Option.some('Hafs'));
        assert.deepStrictEqual(
            corpus.surahs.map((surah) => surah.number),
            Array.range(1, 114),
        );
        assert.strictEqual(corpus.surahs.flatMap((surah) => surah.ayahs).length, 6236);
        assert.strictEqual(corpus.pages.length, 604);
        assert.strictEqual((yield* corpus.surah('البقرة')).number, 2);
        assert.strictEqual((yield* corpus.surah('Al-Baqarah')).number, 2);
        const first = yield* corpus.ayah([1, 1]);
        assert.strictEqual(first.text, 'بِسۡمِ ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ');
        assert.deepStrictEqual(first.basmalah, Option.none());
        assert.strictEqual((yield* corpus.ayah([114, 6])).text, 'مِنَ ٱلۡجِنَّةِ وَٱلنَّاسِ');
    }),
);

it.effect(
    'uses the supplied mushaf JSON and applies marks and line-break render flags',
    Effect.fnUntraced(function* () {
        const json = yield* Effect.promise(() => readFile(new URL('./data/hafs.json', import.meta.resolve('@quran.ws/text')), 'utf-8'));
        const document = yield* Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Unknown)))(json);
        const words = yield* Schema.decodeUnknownEffect(Schema.Array(Schema.String))(document['words']);
        const custom = yield* Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown))({ ...document, words: ['fixture', ...words.slice(1)] });
        const corpus = yield* Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.some(custom), render: { marks: ['waqf'], lines: true } }));
        assert.strictEqual((yield* corpus.ayah([1, 1])).text, 'fixture ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ');
        assert.strictEqual((yield* corpus.ayah([2, 2])).text, 'ذَٰلِكَ ٱلۡكِتَٰبُ لَا رَيۡبَۛ فِيهِۛ هُدࣰى\nلِّلۡمُتَّقِينَ');
        assert.strictEqual((yield* corpus.page(1)).text.startsWith('fixture ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ ۝١ '), true);
    }),
);

it.effect(
    'decodes renamed CSV columns, mixed Arabic and Persian digits, quoted fields, and sorted unique chapter and verse references',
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
        assert.strictEqual((yield* corpus.surah('Custom One')).number, 1);
        assert.strictEqual((yield* corpus.surah('البقرة')).number, 2);
        assert.deepStrictEqual(corpus.pages, []);
    }),
);

it.effect(
    'reports orphan CSV references together instead of silently dropping their verses',
    Effect.fnUntraced(function* () {
        const failure = yield* Effect.flip(csv({ ayahs: 'chapter,verse,content\n3,1,Third\n4,1,Fourth' }));
        assert.instanceOf(failure, SearchError);
        assert.include(failure, { subject: 'surah' });
        assert.deepStrictEqual(failure.query, Option.some('3, 4'));
        assert.deepStrictEqual(failure.candidates.toSorted(), ['1', '2']);
    }),
);

it.effect.each([
    { name: 'invalid chapter', surahs: 'chapter,title\n115,Unknown', ayahs: 'chapter,verse,content\n115,1,Text', detail: '115' },
    { name: 'verse after the end of Al-Fatihah', surahs: 'chapter,title\n1,Opening', ayahs: 'chapter,verse,content\n1,8,Text', detail: '1:8' },
])(
    'rejects $name under Hafs counting',
    Effect.fnUntraced(function* ({ surahs, ayahs, detail }) {
        const failure = yield* Effect.flip(csv({ surahs, ayahs, riwayah: Option.some('Hafs') }));
        assert.instanceOf(failure, Schema.SchemaError);
        assert.include(failure.message, detail);
    }),
);

it.effect(
    'page line spans are half-open UTF-16 slices, with exactly one separator between adjacent lines',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        const pages = yield* Effect.forEach([1, 2, 604] as const, (number) => corpus.page(number));
        assert.strictEqual(pages[0].lines[0].text, 'بِسۡمِ ٱللَّهِ ٱلرَّحۡمَٰنِ ٱلرَّحِيمِ ۝١');
        assert.strictEqual(pages[0].lines.length, 7);
        pages.forEach(({ text, lines }) => {
            assert.strictEqual(lines[0].start, 0);
            assert.strictEqual(lines.at(-1)?.end, text.length);
            assert.deepStrictEqual(
                lines.map(({ start, end }) => text.slice(start, end)),
                lines.map((line) => line.text),
            );
            assert.deepStrictEqual(
                Array.zip(lines, lines.slice(1)).map(([left, right]) => text.slice(left.end, right.start)),
                Array.makeBy(lines.length - 1, () => ' '),
            );
        });
    }),
);

it.effect.each([0, 605])(
    'refuses printed page %i outside the 1-based edition',
    Effect.fnUntraced(function* (number) {
        const corpus = yield* hafs;
        const failure = yield* Effect.flip(corpus.page(number));
        assert.deepInclude(failure, { subject: 'page', reason: { _tag: 'Missing' }, query: Option.some(String(number)) });
        assert.strictEqual(failure.candidates.length, 604);
    }),
);

it.effect(
    'looks up sparse custom verses by reference and applies inclusive bounds without inventing absent verses',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        const selected = yield* corpus.select(select({ _tag: 'Surah', surah: 'Custom One', from: 2, to: 3 }));
        assert.deepStrictEqual(
            selected.map(({ number, text }) => [number, text]),
            [[3, 'Gamma']],
        );
        const missing = yield* Effect.flip(corpus.ayah([1, 2]));
        assert.deepInclude(missing, { subject: 'ayah text', reason: { _tag: 'Missing' }, query: Option.some('1:2') });
        const chapter = yield* Effect.flip(corpus.surah('Unknown'));
        assert.deepInclude(chapter, { subject: 'surah', reason: { _tag: 'Missing' }, query: Option.some('Unknown') });
    }),
);

it.effect.each([
    { from: 3, to: 1 },
    { from: 1, to: 4 },
    { from: 2, to: 2 },
])(
    'rejects sparse chapter bounds $from–$to that are reversed, oversized or empty',
    Effect.fnUntraced(function* ({ from, to }) {
        const corpus = yield* csv();
        const failure = yield* Effect.flip(corpus.select(select({ _tag: 'Surah', surah: '1', from, to })));
        assert.deepInclude(failure, { reason: { _tag: 'Missing' }, query: Option.some(`${from}-${to}`), candidates: ['1', '3'] });
    }),
);

it.effect.each([
    { part: 'juz', number: 30, count: 564, first: [78, 1], last: [114, 6] },
    { part: 'hizb', number: 2, count: 67, first: [2, 75], last: [2, 141] },
    { part: 'rubAlHizb', number: 9, count: 16, first: [2, 142], last: [2, 157] },
    { part: 'page', number: 604, count: 15, first: [112, 1], last: [114, 6] },
    { part: 'manzil', number: 7, count: 1606, first: [50, 1], last: [114, 6] },
    { part: 'ruku', number: 35, count: 4, first: [2, 254], last: [2, 257] },
] as const)(
    'selects $part $number in Hafs count across its complete reference range',
    Effect.fnUntraced(function* ({ part, number, count, first, last }) {
        const corpus = yield* hafs;
        const ayahs = yield* corpus.select(select({ _tag: 'Part', part, number }));
        assert.strictEqual(ayahs.length, count);
        assert.deepStrictEqual([ayahs[0], ayahs.at(-1)], [yield* corpus.ayah([...first]), yield* corpus.ayah([...last])]);
    }),
);

it.effect(
    'clips counted surahs and parts by their 1-based inclusive ordinals',
    Effect.fnUntraced(function* () {
        const corpus = yield* hafs;
        const chapter = yield* corpus.select(select({ _tag: 'Surah', surah: '2', from: 255, to: 257 }));
        assert.deepStrictEqual(
            chapter.map((ayah) => ayah.number),
            [255, 256, 257],
        );
        const page = yield* corpus.select(select({ _tag: 'Part', part: 'page', number: 604, from: 4, to: 6 }));
        assert.deepStrictEqual(
            page,
            yield* Effect.forEach(
                [
                    [112, 4],
                    [113, 1],
                    [113, 2],
                ] as const,
                (ref) => corpus.ayah([...ref]),
            ),
        );
        const bounds = yield* Effect.flip(corpus.select(select({ _tag: 'Surah', surah: '1', to: 8 })));
        assert.deepInclude(bounds, { reason: { _tag: 'Missing' }, query: Option.some('1-8') });
        const division = yield* Effect.flip(corpus.select(select({ _tag: 'Part', part: 'juz', number: 31 })));
        assert.deepInclude(division, { reason: { _tag: 'Missing' }, query: Option.some('31'), candidates: Array.range(1, 30).map(String) });
    }),
);

it.effect(
    'aggregates every missing verse of a counted selection and refuses division selection without riwayah metadata',
    Effect.fnUntraced(function* () {
        const counted = yield* csv({ riwayah: Option.some('Hafs') });
        const missing = yield* Effect.flip(counted.select(select({ _tag: 'Part', part: 'ruku', number: 1, from: 1, to: 5 })));
        assert.deepInclude(missing, { subject: 'ayah text', reason: { _tag: 'Missing' }, query: Option.some('1:2, 1:4, 1:5') });
        const custom = yield* csv();
        const unknown = yield* Effect.flip(custom.select(select({ _tag: 'Part', part: 'juz', number: 1 })));
        assert.deepInclude(unknown, { subject: 'riwayah counting juz', reason: { _tag: 'Missing' } });
        assert.deepStrictEqual(unknown.candidates, ['Bazzi', 'Douri', 'Hafs', 'Qalun', 'Qunbul', 'Shuba', 'Sousi', 'Warsh']);
    }),
);

it.effect.each([
    { name: 'prefers the arabic verse marker', covered: ['۝٣', '﴿٣﴾'], digits: Option.none<Digits>(), alternatives: '۝٣﴿٣﴾', mark: '۝٣' },
    { name: 'uses the enclosing ornaments when the primary marker is missing', covered: ['﴿٣﴾'], digits: Option.none<Digits>(), alternatives: '۝٣﴿٣﴾', mark: '﴿٣﴾' },
    { name: 'formats the fallback with requested Latin digits', covered: ['﴿3﴾'], digits: Digits.of('latn'), alternatives: '۝3﴿3﴾', mark: '﴿3﴾' },
])(
    '$name',
    Effect.fnUntraced(function* ({ covered, digits, alternatives, mark }) {
        const corpus = yield* csv();
        const selection = select({ _tag: 'Surah', surah: '1', from: 3, to: 3 });
        const text = yield* corpus.text(selection, {
            separator: '\n',
            digits,
            covers: (marks) =>
                Effect.sync(() => {
                    assert.strictEqual(marks, alternatives);
                    return (candidate: string) => covered.includes(candidate);
                }),
        });
        assert.strictEqual(text, `Gamma\u00A0${mark}\n`);
    }),
);

it.effect(
    'refuses to mark a verse if neither glyph representation is supported',
    Effect.fnUntraced(function* () {
        const corpus = yield* csv();
        const failure = yield* Effect.flip(
            corpus.text(select({ _tag: 'Surah', surah: '1', from: 3, to: 3 }), {
                separator: '\n',
                digits: Option.none(),
                covers: () => Effect.succeed(() => false),
            }),
        );
        assert.deepInclude(failure, { subject: 'ayah mark covered by face', reason: { _tag: 'Missing' }, query: Option.some('3'), candidates: ['۝٣', '﴿٣﴾'] });
    }),
);

it.effect(
    'renders an unnumbered basmalah once, followed by two numbered verses with a separator after each line',
    Effect.fnUntraced(function* () {
        const corpus = yield* Schema.decodeEffect(Corpus)({
            surahs: [
                {
                    number: 2,
                    names: ['Fixture'],
                    ayahs: [
                        { number: 1, text: 'First', basmalah: 'Invocation' },
                        { number: 2, text: 'Second' },
                    ],
                },
            ],
            pages: [],
        });
        const text = yield* corpus.text(select({ _tag: 'Surah', surah: 'Fixture' }), {
            separator: '\n',
            digits: Digits.of('latn'),
            covers: (marks) =>
                Effect.sync(() => {
                    assert.strictEqual(marks, '۝1﴿1﴾۝2﴿2﴾');
                    return (candidate: string) => ['۝1', '﴿2﴾'].includes(candidate);
                }),
        });
        assert.strictEqual(text, 'Invocation\nFirst\u00A0۝1\nSecond\u00A0﴿2﴾\n');
    }),
);

it.effect(
    'verifies ordered UTF-8 SHA-256 edition bytes before translating code-point spans to UTF-16, including astral characters and missing keys',
    Effect.fnUntraced(function* () {
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                vi.resetModules();
                return vi.doMock<unknown>(import('@quran.ws/tajwid-annotations', { with: { type: 'json' } }), () => ({
                    default: {
                        edition: { sha256: EDITION },
                        ruleIds: ['first-rule', 'second-rule'],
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
        const { QuranError } = yield* Effect.promise(() => import('@rasm/quran/errors'));
        const corpus = yield* Schema.decodeEffect(module.Corpus)(tajweedSource('A😀ب𞸀C'));
        const spans = yield* corpus.tajweed([1, 2]);
        assert.deepStrictEqual(spans, [
            { start: 1, end: 4, rule: 'first-rule' },
            { start: 4, end: 7, rule: 'second-rule' },
        ]);
        assert.deepStrictEqual(
            spans.map(({ start, end }) => 'A😀ب𞸀C'.slice(start, end)),
            ['😀ب', '𞸀C'],
        );
        assert.deepStrictEqual(yield* corpus.tajweed([2, 1]), []);
        const badSpan = yield* Effect.flip(corpus.tajweed([1, 1]));
        assert.instanceOf(badSpan, QuranError);
        assert.deepInclude(badSpan, { reason: { _tag: 'Unreadable' }, subject: 'tajweed span 0-6 of 1:1' });

        const changed = yield* Schema.decodeEffect(module.Corpus)(tajweedSource('A😀ب𞸀D'));
        const mismatch = yield* Effect.flip(changed.tajweed([1, 2]));
        assert.instanceOf(mismatch, QuranError);
        assert.deepStrictEqual(mismatch.reason, { _tag: 'Mismatched', expected: EDITION, actual: 'e7aefa197265f3b9a31083e61fb20044fc7b2f3059c67c5880c9f59ae0eca0ce' });
    }, Effect.provide(Digest.layerWebCrypto)),
);
