import { Workload } from '@rasm/bench/workload';
import { Array, identity, Order, Struct } from 'effect';
import { Bidi, CaseMapper, GraphemeClusterSegmenter, LineSegmenter, Locale, WordSegmenter } from 'icu';
import { assert, describe, it } from 'vitest';
import { coldLoad } from '#/cold-load';
import { passage } from '#/passage';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENCODER = new TextEncoder();
const RIGHT_TO_LEFT = /[\p{Script=Arabic}&&\p{L}]/v;
const LEFT_TO_RIGHT = /\p{Script=Latin}/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const boundaries = (text: string, granularity: 'grapheme' | 'word') => [...Array.fromIterable(new Intl.Segmenter('en', { granularity }).segment(text)).map(Struct.get('index')), text.length];

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('icu', () => {
    it('module load in a fresh worker', async ({ bench }) => {
        await Workload.measure(bench, [[1, 'icu']], (workload) => [workload('icu.import modules', { work: coldLoad, verify: ({ exported }) => assert.includeMembers([...exported], Struct.keys({ Bidi, CaseMapper, LineSegmenter })), digest: Struct.get('exported') })]);
    });

    it('segmentation, bidirectional order, and case mapping', async ({ bench }) => {
        const line = LineSegmenter.createAuto();
        const word = WordSegmenter.createAuto();
        const grapheme = new GraphemeClusterSegmenter();
        const bidi = new Bidi();
        const turkish = Locale.fromString('tr');
        await Workload.measure(
            bench,
            [100, 20_000].map((length) => [length, { mixed: passage('mixed', length), turkish: passage('turkish', length) }] as const),
            (workload) => [
                workload('segmenter.segment chars', {
                    work: ({ mixed }) => ({ lines: [...line.segment(mixed)], words: [...word.segment(mixed)], graphemes: [...grapheme.segment(mixed)] }),
                    verify: ({ lines, words, graphemes }, { mixed }) => {
                        assert.deepStrictEqual(graphemes, boundaries(mixed, 'grapheme'));
                        assert.deepStrictEqual(words, boundaries(mixed, 'word'));
                        assert.deepStrictEqual([lines.at(0), lines.at(-1)], [0, mixed.length]);
                        assert.isTrue(lines.every((boundary) => boundary === 0 || boundary === mixed.length || mixed[boundary - 1] === ' ' || mixed[boundary - 1] === '-'));
                    },
                    cost: identity,
                }),
                workload('bidi.reorderVisual chars', {
                    work: ({ mixed }) => {
                        const paragraph = bidi.forText(mixed, Bidi.levelLtr());
                        const levels = Array.makeBy(paragraph.size, (index) => paragraph.levelAt(index));
                        return { levels, visual: [...bidi.reorderVisual(levels).asSlice] };
                    },
                    verify: ({ levels, visual }, { mixed }) => {
                        const characters = Array.fromIterable(mixed).flatMap((character) => Array.replicate(character, ENCODER.encode(character).length));
                        assert.strictEqual(levels.length, characters.length);
                        assert.isTrue(Array.zipWith(levels, characters, (level, character) => (Bidi.levelIsRtl(level) ? !LEFT_TO_RIGHT.test(character) : !RIGHT_TO_LEFT.test(character))).every(Boolean));
                        assert.deepStrictEqual(visual.toSorted(Order.Number), Array.makeBy(characters.length, identity));
                    },
                    cost: identity,
                }),
                workload('CaseMapper.uppercase Turkish chars', { work: ({ turkish: text }) => CaseMapper.uppercaseWithCompiledData(text, turkish), verify: (output, { turkish: text }) => assert.strictEqual(output, text.toLocaleUpperCase('tr')), cost: identity }),
            ],
        );
    });
});
