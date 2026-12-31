import { assert, it } from '@effect/vitest';
import { placeLabels } from '@rasm/web-charts/labels';
import { Array, Number, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Label = Schema.Struct({ position: Schema.Int.check(Schema.isBetween({ minimum: -20, maximum: 120 })), size: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 30 })), weight: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 })) });

// --- [FIXTURES] ------------------------------------------------------------------------

const box = { start: 0, end: 100, gap: 2 };

const low = ({ position, size }: typeof Label.Type) => position - size / 2;
const high = ({ position, size }: typeof Label.Type) => position + size / 2;

const distanceMoved = (from: readonly (typeof Label.Type)[], to: readonly (typeof Label.Type)[]) => Number.sumAll(Array.zipWith(from, to, (one, other) => (one.position - other.position) ** 2));

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('keeps labels in order, apart and inside their box, and drops one alone where it cannot fit beside heavier ones', { labels: Schema.Array(Label).check(Schema.isMaxLength(12)) }, ({ labels }) => {
    const rows = labels.map((label, id) => ({ ...label, id }));
    const placedLabels = placeLabels(rows, box);
    const kept = new Set(placedLabels.map(({ id }) => id));
    const positions = placedLabels.map(({ id }) => rows[id]?.position ?? 0);
    assert.deepStrictEqual(positions, positions.toSorted(Number.Order));
    placedLabels.forEach((label, index) => {
        assert.isAtLeast(low(label), (index === 0 ? box.start : high(placedLabels[index - 1] ?? label) + box.gap) - 1e-9);
        assert.isAtMost(high(label), box.end + 1e-9);
    });
    rows.filter(({ id }) => !kept.has(id)).forEach((dropped) => {
        const heavier = placedLabels.filter(({ weight }) => weight >= dropped.weight);
        assert.isAbove(Number.sumAll([...heavier, dropped].map(({ size }) => size + box.gap)), box.end - box.start + box.gap);
    });
});

it.prop(
    'moves labels less than any other arrangement of the same labels does',
    { labels: Schema.Array(Label.mapFields(({ position, weight }) => ({ position, weight, size: Schema.Literal(10) }))).check(Schema.isBetweenLength(2, 8)), nudges: Schema.Array(Schema.Finite.check(Schema.isBetween({ minimum: -5, maximum: 5 }))).check(Schema.isBetweenLength(8, 8)) },
    ({ labels, nudges }) => {
        const rows = Array.sortWith(labels, ({ position }) => position, Number.Order);
        const placedLabels = placeLabels(rows, box);
        const other = placedLabels.map((label, index) => ({ ...label, position: label.position + (nudges[index] ?? 0) }));
        const allowed = other.every((label, index) => low(label) >= (index === 0 ? box.start : high(other[index - 1] ?? label) + box.gap) && high(label) <= box.end);
        assert.isTrue(!allowed || distanceMoved(rows, placedLabels) <= distanceMoved(rows, other) + 1e-6);
    },
);

it('spreads names that meet to both sides of where they meet', () => {
    const placedLabels = placeLabels(
        [48, 50, 52].map((position) => ({ position, size: 10, weight: 1 })),
        { start: 0, end: 100 },
    );
    assert.deepStrictEqual(
        placedLabels.map(({ position }) => position),
        [40, 50, 60],
    );
});
