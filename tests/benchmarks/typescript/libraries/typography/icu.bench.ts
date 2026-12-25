import { coldImport } from '@rasm/bench/cold-import';
import { Workload } from '@rasm/bench/workload';
import { GraphemeClusterSegmenter, LineSegmenter, WordSegmenter } from '@rasm/icu/icu4x';
import { Array, Struct } from 'effect';
import { assert, describe, it } from 'vitest';
import { passage } from '#/passage';

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundaries = (text: string, granularity: 'grapheme' | 'word') => [...Array.fromIterable(new Intl.Segmenter('en', { granularity }).segment(text)).map(Struct.get('index')), text.length];

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/icu', () => {
    it('module load in a fresh worker', async ({ bench }) => {
        await Workload.measure(bench, [[1, import.meta.resolve('@rasm/icu/icu4x')]], (workload) => [workload('icu.import modules', { work: coldImport, verify: ({ exported }) => assert.includeMembers([...exported], Struct.keys({ LineSegmenter, WordSegmenter })), digest: Struct.get('exported') })]);
    });

    it('segmentation', async ({ bench }) => {
        const line = LineSegmenter.createAuto();
        const word = WordSegmenter.createAuto();
        const grapheme = new GraphemeClusterSegmenter();
        await Workload.measure(
            bench,
            [200, 2000].map((length) => {
                const mixed = passage('mixed', length);
                return [length, { mixed, grapheme: boundaries(mixed, 'grapheme'), word: boundaries(mixed, 'word') }] as const;
            }),
            (workload) => [
                workload('segmenter.segment chars', {
                    work: ({ mixed }) => ({ lines: [...line.segment(mixed)], words: [...word.segment(mixed)], graphemes: [...grapheme.segment(mixed)] }),
                    verify: ({ lines, words, graphemes }, { mixed, grapheme: expectedGraphemes, word: expectedWords }) => {
                        assert.deepStrictEqual([graphemes, words], [expectedGraphemes, expectedWords]);
                        assert.deepStrictEqual([lines.at(0), lines.at(-1)], [0, mixed.length]);
                        assert.isTrue(lines.includes(mixed.indexOf(' ') + 1) && lines.every((boundary, index) => boundary === 0 || (boundary > (lines[index - 1] ?? 0) && (boundary === mixed.length || mixed[boundary - 1] === ' ' || mixed[boundary - 1] === '-'))));
                    },
                }),
            ],
        );
    });
});
