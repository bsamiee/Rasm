import { assert, describe, it } from '@effect/vitest';
import { sortByReadingOrder } from '@rasm/pdf/content/sort-by-reading-order';
import { Box } from '@rasm/vector/primitives/box';

// --- [FIXTURES] ------------------------------------------------------------------------

const page = (texts: readonly [string, string, string, string, string]) =>
    [
        { x: 0, y: 0, width: 210, height: 10 },
        { x: 110, y: 20, width: 100, height: 60 },
        { x: 0, y: 20, width: 100, height: 40 },
        { x: 110, y: 90, width: 100, height: 20 },
        { x: 0, y: 70, width: 100, height: 40 },
    ].map((box, index) => ({ text: texts[index] ?? '', bounds: Box.make(box) }));

// --- [TESTS] ---------------------------------------------------------------------------

describe(sortByReadingOrder, () => {
    it.each([
        { script: 'Latin', texts: ['Title', 'right 1', 'left 1', 'right 2', 'left 2'], expected: ['Title', 'left 1', 'left 2', 'right 1', 'right 2'] },
        { script: 'Arabic', texts: ['عنوان', 'یمین ۱', 'یسار ۱', 'یمین ۲', 'یسار ۲'], expected: ['عنوان', 'یمین ۱', 'یمین ۲', 'یسار ۱', 'یسار ۲'] },
    ] as const)('reads a $script page in two columns under a title one column after the other', ({ texts, expected }) => {
        const read = sortByReadingOrder(page(texts), { bounds: ({ bounds }) => bounds, text: ({ text }) => text });
        assert.deepStrictEqual<readonly string[]>(
            read.map(({ text }) => text),
            expected,
        );
    });
});
