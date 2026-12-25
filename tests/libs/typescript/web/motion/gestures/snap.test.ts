import { assert, it } from '@effect/vitest';
import { Snap } from '@rasm/web-motion/gestures/snap';

// --- [FIXTURES] ------------------------------------------------------------------------

const limits = { minimum: 0, maximum: 95 };

// --- [TESTS] ---------------------------------------------------------------------------

it.each([
    { rule: 'nearest detent', snap: Snap.cases.Detents.make({ positions: [0, 40, 90] }), landing: 60, place: 40 },
    { rule: 'detent held inside the limits', snap: Snap.cases.Detents.make({ positions: [0, 400] }), landing: 70, place: 95 },
    { rule: 'landing where no detent is near enough', snap: Snap.cases.Detents.make({ positions: [0, 40], tolerance: 10 }), landing: 60, place: 60 },
    { rule: 'landing inside the limits where there is no detent', snap: Snap.cases.Detents.make({ positions: [] }), landing: 300, place: 95 },
    { rule: 'nearest multiple of a step', snap: Snap.cases.Stride.make({ step: 20, offset: 5 }), landing: 52, place: 45 },
    { rule: 'limit past the last multiple', snap: Snap.cases.Stride.make({ step: 40 }), landing: 94, place: 80 },
    { rule: 'nearest edge', snap: Snap.cases.Edges.make({}), landing: 50, place: 95 },
    { rule: 'landing away from both edges', snap: Snap.cases.Edges.make({ tolerance: 24 }), landing: 50, place: 50 },
])('takes the $rule', ({ snap, landing, place }) => {
    assert.strictEqual(Snap.resolve(snap, landing, limits), place);
});

it('takes the landing where an edge has no limit', () => {
    assert.strictEqual(Snap.resolve(Snap.cases.Edges.make({}), -500), -500);
});

it.each([
    { rule: 'nearest slot, and never the column of one with the row of another', landing: { x: 90, y: 50 }, reach: {}, place: { x: 95, y: 0 } },
    { rule: 'landing where every slot is too far', landing: { x: 45, y: 45 }, reach: { tolerance: 20 }, place: { x: 45, y: 45 } },
])('takes the $rule', ({ landing, reach, place }) => {
    const points = [
        { x: 0, y: 60 },
        { x: 400, y: 0 },
    ] as const;

    assert.deepStrictEqual(Snap.resolvePoint({ points, ...reach }, landing, { x: limits, y: {} }), place);
});
