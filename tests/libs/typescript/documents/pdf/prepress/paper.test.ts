import { assert, describe, it } from '@effect/vitest';
import { Paper } from '@rasm/pdf/prepress/paper';
import { Option, Record } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

describe('paper', () => {
    it('finds a standard format in either orientation, within a tolerance in points', () => {
        const findFormat = ([width, height]: readonly [number, number]) =>
            new Paper({ width, height }).format(1).pipe(
                Option.map(({ size, rotated }) => [size.name, rotated]),
                Option.getOrUndefined,
            );
        const sheets = [
            [595.28, 841.89],
            [841.89, 595.28],
            [596.18, 841.89],
            [597.28, 841.89],
        ] as const;
        assert.deepStrictEqual(sheets.map(findFormat), [['A4', false], ['A4', true], ['A4', false], undefined]);
    });

    it('gives a series by name, each paper of the size it is found by', () => {
        const papers = Paper.series('a');
        const names = Record.map(papers, (paper) =>
            paper.format(1).pipe(
                Option.map(({ size }) => size.name),
                Option.getOrUndefined,
            ),
        );
        assert.deepStrictEqual(
            names,
            Record.map(papers, (_, name) => name),
        );
        assert.deepStrictEqual(Option.fromUndefinedOr(papers['A4']), Paper.byName('a4'));
        assert.deepStrictEqual(Paper.series('absent'), {});
    });

    it('weighs a square meter at its grammage', () => {
        assert.closeTo(new Paper({ width: 7200 / 2.54, height: 7200 / 2.54 }).weight(80), 80, 1e-9);
    });
});
