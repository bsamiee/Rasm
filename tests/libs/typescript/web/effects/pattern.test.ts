import { assert, it } from '@effect/vitest';
import { Pattern } from '@rasm/web-effects/pattern';
import { Array, Order, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const ordered = Array.sort(Order.Tuple([Order.Number, Order.Number]));

// --- [FIXTURES] ------------------------------------------------------------------------

const Case = Schema.Struct({ cell: Schema.Struct({ width: Schema.Literals([4, 7, 12]), height: Schema.Literals([5, 9]) }), radius: Schema.Literals([1, 6, 15]), sites: Schema.NonEmptyArray(Schema.Tuple([Schema.Literals([0, 0.5, 1, 2.25]), Schema.Literals([0, 0.5, 1])])).check(Schema.isMaxLength(3)) });

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('lists each copy of a mark that reaches into one period, and no other', [Case], ([{ cell, radius, sites }]) => {
    const { width, height, sites: listed } = Pattern.make({ cell, mark: { _tag: 'Dot', radius }, sites }).tile();
    const copies = Array.cartesian(Array.range(-9, 9), Array.range(-9, 9)).flatMap(([across, down]) => sites.map(([column, row]) => [(column + 0.5) * cell.width + across * width, (row + 0.5) * cell.height + down * height] as const));
    assert.deepStrictEqual(ordered(listed), ordered(copies.filter(([x, y]) => x > -radius && x < width + radius && y > -radius && y < height + radius)));
});
