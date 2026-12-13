import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Struct } from 'effect';
import { assert, describe, it } from 'vitest';
import { Wasm } from '#/wasm';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(100, 20_000);

// --- [STATE] ---------------------------------------------------------------------------

const icu = await Effect.runPromise(Wasm.load(() => import('icu')));
const { TypographyCorpus } = await import('#/corpus');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/icu', () => {
    it('loads the ICU4X WASM module graph in a fresh worker', async ({ bench }) => {
        await bench.compare(
            BenchmarkCase.async(bench, 'icu.load cold', {
                work: () => Effect.runPromise(Wasm.cold('icu')),
                validate: ({ proof }) => assert.strictEqual(proof, '0,2,3,4,5,6,7'),
                fingerprint: Struct.get('proof'),
            }),
        );
    });

    it('segments, reorders, and case-maps mixed-script paragraphs over baked data', async ({ bench }) => {
        const { Bidi, CaseMapper, GraphemeClusterSegmenter, LineSegmenter, Locale, WordSegmenter } = icu.module;
        const line = LineSegmenter.createAuto();
        const word = WordSegmenter.createAuto();
        const grapheme = new GraphemeClusterSegmenter();
        const bidi = new Bidi();
        const turkish = Locale.fromString('tr');
        const collectBeforeMeasurement = { beforeEach: () => Effect.runPromise(Wasm.collect) };
        const workloads = Array.map(SIZES, (length) => {
            const text = TypographyCorpus.text(TypographyCorpus.mixed, length);
            const turkishText = TypographyCorpus.text('İstanbul ışıltılı bir mimarlık arşivini barındırıyor. istanbul ve İzmir. ', length);
            assert.isTrue(text.isWellFormed());
            const segment = () => {
                const info = bidi.forText(text, Bidi.levelLtr());
                const levels = Array.makeBy(info.size, (index) => info.levelAt(index));
                return {
                    lines: [...line.segment(text)],
                    words: [...word.segment(text)],
                    graphemes: [...grapheme.segment(text)],
                    levels,
                    visual: bidi.reorderVisual(levels).asSlice,
                };
            };
            const uppercase = () => CaseMapper.uppercaseWithCompiledData(turkishText, turkish);
            return [
                {
                    run: segment,
                    task: BenchmarkCase.sync(bench, `segmenter.segment+bidi.reorderVisual ${length} chars`, {
                        work: segment,
                        validate: (result) => {
                            assert.isTrue([result.lines, result.words, result.graphemes].every((boundaries) => boundaries[0] === 0 && boundaries.at(-1) === text.length));
                            assert.strictEqual(result.visual.length, new TextEncoder().encode(text).length);
                            assert.strictEqual(new Set(result.visual).size, result.visual.length);
                            assert.isTrue(result.levels.some((level) => Bidi.levelIsRtl(level)));
                        },
                        options: collectBeforeMeasurement,
                    }),
                },
                {
                    run: uppercase,
                    task: BenchmarkCase.sync(bench, `caseMapper.uppercase tr ${length} chars`, {
                        work: uppercase,
                        validate: (result) => {
                            assert.strictEqual(result, turkishText.toLocaleUpperCase('tr'));
                            assert.strictEqual(result.length, turkishText.length);
                            assert.include(result, 'İSTANBUL');
                        },
                        options: collectBeforeMeasurement,
                    }),
                },
            ];
        });
        const capacity = await Effect.runPromise(
            Wasm.stable(icu.memory, () =>
                workloads.flat().forEach(({ run }) => {
                    run();
                }),
            ),
        );
        await Oracle.scale(
            bench,
            Array.map(workloads, (row) => row.map(Struct.get('task'))),
        );
        assert.strictEqual(icu.memory.buffer.byteLength, capacity);
    });
});
