import { assert, it } from '@effect/vitest';
import { CollectionHero } from '@rasm/web-ui/collections/hero';
import { Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const geometry = { width: 200, neighborScale: 0.8, gap: { hero: 16, neighbors: 8, pair: 2 } };

const integer = (minimum: number, maximum: number) => Schema.Int.check(Schema.isBetween({ minimum, maximum }));

// --- [TESTS] ---------------------------------------------------------------------------

it('centers the strip, and spans a pair with one box', () => {
    const { items, pairs, size } = CollectionHero.computeLayout(geometry, { count: 3, activeIndex: 1, availableSize: 1000, isPair: (previous) => previous === 1 });

    assert.strictEqual(size, 160 + 16 + 200 + 2 + 160);
    assert.deepStrictEqual(items, [
        { index: 0, scale: 0.8, offset: -1, position: -189 },
        { index: 1, scale: 1, offset: 0, position: 7 },
        { index: 2, scale: 0.8, offset: 1, position: 189 },
    ]);
    assert.deepStrictEqual(pairs, [{ index: 1, position: 88, size: 362 }]);
});

it.each([
    { activeIndex: 0, startIndex: 0, expected: 0 },
    { activeIndex: 2, startIndex: 0, expected: 0 },
    { activeIndex: 3, startIndex: 0, expected: 1 },
    { activeIndex: 5, startIndex: 5, expected: 4 },
    { activeIndex: 19, startIndex: 5, expected: 16 },
])('starts at $expected with item $activeIndex active after a start at $startIndex, a neighbor in sight', ({ activeIndex, startIndex, expected }) => {
    assert.strictEqual(CollectionHero.computeLayout(geometry, { count: 20, activeIndex, availableSize: 800, startIndex }).startIndex, expected);
});

it('leaves the strip where it stands while a visible item turns active, without a margin', () => {
    const start = (margin: number, activeIndex: number) => CollectionHero.computeLayout({ ...geometry, margin }, { count: 20, activeIndex, availableSize: 800, startIndex: 5 }).startIndex;
    const { capacity } = CollectionHero.computeLayout(geometry, { count: 20, activeIndex: 5, availableSize: 800 });

    assert.deepStrictEqual([start(0, 5), start(0, 4 + capacity)], [5, 5]);
    assert.deepStrictEqual([start(1, 5), start(1, 4 + capacity)], [4, 6]);
});

it('keeps the active item at the center when aligned to it', () => {
    const { items } = CollectionHero.computeLayout({ ...geometry, align: 'center' }, { count: 20, activeIndex: 0, availableSize: 1000 });

    assert.strictEqual(items[0]?.position, 0);
});

it.prop('shows the active item at full size, fits the available size and counts every hidden item', { count: integer(1, 40), activeIndex: integer(0, 39), availableSize: integer(200, 2000), startIndex: integer(0, 40) }, ({ count, activeIndex, availableSize, startIndex }) => {
    const layout = CollectionHero.computeLayout(geometry, { count, activeIndex: activeIndex % count, availableSize, startIndex });

    assert.isTrue(layout.items.some(({ offset, scale }) => offset === 0 && scale === 1));
    assert.isAtMost(layout.size, availableSize);
    assert.strictEqual(layout.previousCount + layout.items.length + layout.nextCount, count);
});
