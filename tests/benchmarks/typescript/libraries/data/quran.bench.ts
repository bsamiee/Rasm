import { Workload } from '@rasm/bench/workload';
import { Corpus } from '@rasm/quran/corpus';
import { Array, Effect, Function, Number, Option } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const outline = ({ surahs }: Pick<Corpus, 'surahs'>) => surahs.map(({ number, ayahs }) => [number, ayahs.map((ayah) => [ayah.number, ayah.text])]);

// --- [FIXTURES] ------------------------------------------------------------------------

const csv = (header: string, rows: readonly (readonly (number | string)[])[]) => [header, ...rows.map((row) => row.map((field) => `"${String(field).replaceAll('"', '""')}"`).join(','))].join('\n');

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/quran', () => {
    it('Hafs corpus from CSV rows and as rendered surahs', async ({ bench }) => {
        const hafs = await Effect.runPromise(Corpus.decode(Corpus.Source.cases.Mushaf.make({ json: Option.none() })));
        const numerals = new Intl.NumberFormat('ar-EG');
        await Workload.measure(
            bench,
            [hafs.surahs.slice(1, 2), hafs.surahs].map(
                (surahs) =>
                    [
                        Number.sumAll(surahs.map(({ ayahs }) => ayahs.length)),
                        {
                            surahs,
                            source: Corpus.Source.cases.Csv.make({
                                columns: { ayahs: { surah: 'surah', number: 'ayah', text: 'text' }, surahs: { number: 'surah', name: 'name' } },
                                riwayah: Option.some('Hafs'),
                                surahs: csv(
                                    'surah,name',
                                    surahs.map(({ number, names }) => [number, Array.headNonEmpty(names)]),
                                ),
                                ayahs: csv(
                                    'surah,ayah,text',
                                    surahs.flatMap(({ number, ayahs }) => ayahs.map((ayah) => [number, ayah.number, ayah.text])),
                                ),
                            }),
                            selections: surahs.map(({ number }) => Corpus.Selection.cases.Surah.make({ surah: String(number), from: Option.none(), to: Option.none() })),
                        },
                    ] as const,
            ),
            (workload) => [
                workload('Corpus.decode ayahs', { work: ({ source }) => Effect.runPromise(Corpus.decode(source)), verify: (corpus, { surahs }) => assert.deepStrictEqual(outline(corpus), outline({ surahs })), digest: outline }),
                workload('corpus.text ayahs', {
                    work: ({ selections }) => Effect.runSync(Effect.forEach(selections, (selection) => hafs.text(selection, { separator: '\n', digits: Option.none(), covers: () => Effect.succeed(Function.constTrue) }))).join(''),
                    verify: (text, { surahs }) => assert.strictEqual(text, surahs.flatMap(({ ayahs }) => ayahs.flatMap(({ number, text: held, basmalah }) => [...Option.toArray(basmalah), `${held}\u{A0}\u{6DD}${numerals.format(number)}`].map((line) => `${line}\n`))).join('')),
                }),
            ],
        );
    });
});
