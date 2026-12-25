import { Workload } from '@rasm/bench/workload';
import { Corpus } from '@rasm/quran/corpus';
import { Array, Effect } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const outline = ({ ayahs }: Pick<Corpus, 'ayahs'>) => ayahs.map(({ reference, text }) => [...reference, text]);

// --- [FIXTURES] ------------------------------------------------------------------------

const csv = (header: string, rows: readonly (readonly (number | string)[])[]) => [header, ...rows.map((row) => row.map((field) => `"${String(field).replaceAll('"', '""')}"`).join(','))].join('\n');

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/quran', () => {
    it('Hafs corpus from the bundled mushaf and its printed pages', async ({ bench }) => {
        await Workload.measure(bench, [[6236, undefined]], (workload) => [
            workload('Corpus.decode mushaf ayahs', {
                work: () => Effect.runPromise(Corpus.decode({ _tag: 'Mushaf' })),
                verify: ({ ayahs, pages }) => assert.deepStrictEqual([ayahs.length, pages.length, new Set(pages.flatMap((page) => Array.getSomes(page.map(({ reference }) => reference)).map((reference) => reference.join(':')))).size], [6236, 604, 6236]),
                digest: ({ ayahs, pages }) => [outline({ ayahs }), pages],
            }),
        ]);
    });

    it('Hafs corpus from CSV rows', async ({ bench }) => {
        const hafs = await Effect.runPromise(Corpus.decode({ _tag: 'Mushaf', pages: false }));
        await Workload.measure(
            bench,
            [hafs.ayahs.filter(({ reference: [surah] }) => surah === 2), hafs.ayahs].map(
                (ayahs) =>
                    [
                        ayahs.length,
                        {
                            ayahs,
                            source: Corpus.Source.cases.Csv.make({
                                columns: { ayahs: { surah: 'surah', number: 'ayah', text: 'text' }, surahs: { number: 'surah', name: 'name' } },
                                riwayah: 'Hafs',
                                surahs: csv(
                                    'surah,name',
                                    hafs.surahs.map(({ number, names }) => [number, Array.headNonEmpty(names)]),
                                ),
                                ayahs: csv('surah,ayah,text', outline({ ayahs })),
                            }),
                        },
                    ] as const,
            ),
            (workload) => [workload('Corpus.decode ayahs', { work: ({ source }) => Effect.runPromise(Corpus.decode(source)), verify: (corpus, { ayahs }) => assert.deepStrictEqual(outline(corpus), outline({ ayahs })), digest: outline })],
        );
    });
});
