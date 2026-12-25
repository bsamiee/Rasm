import { assert, it } from '@effect/vitest';
import { downsample } from '@rasm/web-charts/downsample';
import { Array, Number, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const Line = Schema.Int.check(Schema.isBetween({ minimum: -1000, maximum: 1000 }))
    .pipe(Schema.NullOr, Schema.Array)
    .check(Schema.isMinLength(200), Schema.isMaxLength(600));

const channels = { x: ({ x }: { readonly x: number }) => x, y: ({ y }: { readonly y: number | null }) => y, columns: 10 };

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('keeps the ends and both extremes of a line within five rows a column', { values: Line }, ({ values }) => {
    const rows = values.map((y, x) => ({ x, y }));
    const kept = downsample(rows, channels);
    const held = (line: readonly { readonly y: number | null }[]) => Array.filter(line, ({ y }) => y !== null).map(({ y }) => y ?? 0);

    assert.isAtMost(kept.length, 50);
    assert.deepStrictEqual([kept[0], kept.at(-1)], [rows[0], rows.at(-1)]);
    assert.deepStrictEqual(
        Array.map([Number.ReducerMin, Number.ReducerMax], (extreme) => extreme.combineAll(held(kept))),
        Array.map([Number.ReducerMin, Number.ReducerMax], (extreme) => extreme.combineAll(held(rows))),
    );
    assert.deepStrictEqual(
        kept,
        kept.toSorted((one, other) => one.x - other.x),
    );
});

it('keeps the peak and the gap of each series, each over its own span', () => {
    const line = [Array.replicate(0, 25), [null], Array.replicate(0, 24), [99], Array.replicate(0, 49)].flat();
    const rows = ['a', 'b'].flatMap((name, series) => line.map((y, index) => ({ name, x: series * 1000 + index, y })));
    const kept = downsample(rows, { x: ({ x }) => x, y: ({ y }) => y, series: ({ name }) => name, columns: 5 });

    assert.deepStrictEqual(
        kept.filter(({ y }) => y !== 0),
        [rows[25], rows[50], rows[125], rows[150]],
    );
});
