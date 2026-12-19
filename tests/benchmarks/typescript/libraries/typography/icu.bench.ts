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
            [100, 20_000].map((length) => {
                const mixed = passage('mixed', length);
                return [length, { mixed, turkish: passage('turkish', length), grapheme: boundaries(mixed, 'grapheme'), word: boundaries(mixed, 'word'), characters: Array.fromIterable(mixed).flatMap((character) => Array.replicate(character, ENCODER.encode(character).length)) }] as const;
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
                workload('bidi.reorderVisual chars', {
                    work: ({ mixed }) => {
                        const paragraph = bidi.forText(mixed, Bidi.levelLtr());
                        const levels = Array.makeBy(paragraph.size, (index) => paragraph.levelAt(index));
                        return { levels, visual: [...bidi.reorderVisual(levels).asSlice] };
                    },
                    verify: ({ levels, visual }, { characters }) => {
                        assert.strictEqual(levels.length, characters.length);
                        assert.isTrue(Array.zipWith(levels, characters, (level, character) => (Bidi.levelIsRtl(level) ? !LEFT_TO_RIGHT.test(character) : !RIGHT_TO_LEFT.test(character))).every(Boolean));
                        assert.deepStrictEqual(visual.toSorted(Order.Number), Array.makeBy(characters.length, identity));
                        const positions = new Map(visual.map((logical, visualIndex) => [logical, visualIndex]));
                        assert.isTrue(levels.every((level, logical) => level % 2 === 0 || levels[logical + 1] !== level || (positions.get(logical) ?? -1) > (positions.get(logical + 1) ?? -1)));
                    },
                }),
                workload('CaseMapper.uppercase Turkish chars', { work: ({ turkish: text }) => CaseMapper.uppercaseWithCompiledData(text, turkish), verify: (output, { turkish: text }) => assert.strictEqual(output, text.toLocaleUpperCase('tr')) }),
            ],
        );
    });
});
