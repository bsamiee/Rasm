import { assert, it } from '@effect/vitest';
import { placeLabels } from '@rasm/web-charts/labels';
import { Array, Number, Schema } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const Label = Schema.Struct({ at: Schema.Int.check(Schema.isBetween({ minimum: -20, maximum: 120 })), size: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 30 })), weight: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 })) });

const box = { start: 0, end: 100, gap: 2 };

const low = ({ at, size }: typeof Label.Type) => at - size / 2;

const high = ({ at, size }: typeof Label.Type) => at + size / 2;

const moved = (from: readonly (typeof Label.Type)[], to: readonly (typeof Label.Type)[]) => Number.sumAll(Array.zipWith(from, to, (one, other) => (one.at - other.at) ** 2));

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('keeps labels in order, apart and inside their box, and drops one alone where it cannot fit beside heavier ones', { labels: Schema.Array(Label).check(Schema.isMaxLength(12)) }, ({ labels }) => {
    const rows = labels.map((label, id) => ({ ...label, id }));
    const placed = placeLabels(rows, box);
    const kept = new Set(placed.map(({ id }) => id));
    const wanted = placed.map(({ id }) => rows[id]?.at ?? 0);

    assert.deepStrictEqual(wanted, wanted.toSorted(Number.Order));
    placed.forEach((label, index) => {
        assert.isAtLeast(low(label), (index === 0 ? box.start : high(placed[index - 1] ?? label) + box.gap) - 1e-9);
        assert.isAtMost(high(label), box.end + 1e-9);
    });
    rows.filter(({ id }) => !kept.has(id)).forEach((dropped) => {
        const heavier = placed.filter(({ weight }) => weight >= dropped.weight);

        assert.isAbove(Number.sumAll([...heavier, dropped].map(({ size }) => size + box.gap)), box.end - box.start + box.gap);
    });
});

it.prop(
    'moves labels less than any other arrangement of the same labels does',
    { labels: Schema.Array(Label.mapFields(({ at, weight }) => ({ at, weight, size: Schema.Literal(10) }))).check(Schema.isBetweenLength(2, 8)), nudges: Schema.Array(Schema.Finite.check(Schema.isBetween({ minimum: -5, maximum: 5 }))).check(Schema.isBetweenLength(8, 8)) },
    ({ labels, nudges }) => {
        const rows = Array.sortWith(labels, ({ at }) => at, Number.Order);
        const placed = placeLabels(rows, box);
        const other = placed.map((label, index) => ({ ...label, at: label.at + (nudges[index] ?? 0) }));
        const allowed = other.every((label, index) => low(label) >= (index === 0 ? box.start : high(other[index - 1] ?? label) + box.gap) && high(label) <= box.end);

        assert.isTrue(!allowed || moved(rows, placed) <= moved(rows, other) + 1e-6);
    },
);

it('spreads names that meet to both sides of where they meet', () => {
    const placed = placeLabels(
        [48, 50, 52].map((at) => ({ at, size: 10, weight: 1 })),
        { start: 0, end: 100 },
    );

    assert.deepStrictEqual(
        placed.map(({ at }) => at),
        [40, 50, 60],
    );
});
