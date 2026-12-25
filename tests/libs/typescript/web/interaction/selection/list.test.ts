import { assert, describe, it } from '@effect/vitest';
import { ListSelection } from '@rasm/web-interaction/selection/list';
import { Array, HashSet } from 'effect';

// --- [FIXTURES] ------------------------------------------------------------------------

const { Action } = ListSelection;

const rules = { ids: ['plan', 'section', 'elevation', 'detail', 'schedule'], mode: 'multiple', behavior: 'replace' } as const;

const listed = ({ selected }: typeof ListSelection.State.Type, { ids }: Pick<Parameters<typeof ListSelection.apply>[2], 'ids'> = rules) => ids.filter((id) => HashSet.has(selected, id));

const after = (actions: readonly (typeof Action.Type)[], given: Parameters<typeof ListSelection.apply>[2] = rules) =>
    listed(
        Array.reduce(actions, ListSelection.empty, (state, action) => ListSelection.apply(state, action, given)),
        given,
    );

const mouse = { shift: false, ctrl: false, meta: false, pointerType: 'mouse' };

const press = (id: string, held: Partial<Parameters<typeof ListSelection.ofPress>[1]> = {}, given: Parameters<typeof ListSelection.apply>[2] = rules) => ListSelection.ofPress(id, { ...mouse, ...held }, given);

// --- [TESTS] ---------------------------------------------------------------------------

describe('extension', () => {
    it('turns around its anchor and takes back what the last one added', () => {
        assert.deepStrictEqual(after([press('elevation'), press('schedule', { shift: true }), press('section', { shift: true })]), ['section', 'elevation']);
    });

    it.each([
        { by: 'Shift', held: { shift: true }, selected: ['elevation', 'detail'] },
        { by: 'Shift and Ctrl', held: { shift: true, ctrl: true }, selected: ['plan', 'elevation', 'detail'] },
    ])('by $by leaves $selected of a row picked apart', ({ held, selected }) => {
        assert.deepStrictEqual(after([press('plan'), press('elevation', { ctrl: true }), press('schedule', held), press('detail', held)]), selected);
    });

    it('fills from its anchor up to the limit', () => {
        assert.deepStrictEqual(after([press('detail'), press('plan', { shift: true })], { ...rules, limit: 2 }), ['elevation', 'detail']);
    });

    it('starts at the first row still selected once its anchor was picked off', () => {
        assert.deepStrictEqual(after([press('section'), press('schedule', { ctrl: true }), press('schedule', { ctrl: true }), press('elevation', { shift: true })]), ['section', 'elevation']);
    });

    it('starts where the pointer was last after everything was cleared', () => {
        assert.deepStrictEqual(after([press('section'), Action.Replaced({ ids: [] }), press('elevation', { shift: true })]), ['section', 'elevation']);
    });

    it('starts at the pressed row where its anchor left the list', () => {
        const fewer = { ...rules, ids: ['plan', 'section', 'elevation'] };
        const state = ListSelection.apply(ListSelection.apply(ListSelection.empty, press('detail'), rules), Action.Reconciled(), fewer);

        assert.deepStrictEqual(listed(ListSelection.apply(state, press('section', { shift: true }), fewer)), ['section']);
    });
});

describe('press', () => {
    it.each([
        { by: 'a mouse', held: {}, selected: ['section'] },
        { by: 'a mouse with Ctrl', held: { ctrl: true }, selected: ['plan', 'section'] },
        { by: 'a finger', held: { pointerType: 'touch' }, selected: ['plan', 'section'] },
        { by: 'a screen reader', held: { pointerType: '' }, selected: ['plan', 'section'] },
    ])('of $by on a second row leaves $selected', ({ held, selected }) => {
        assert.deepStrictEqual(after([press('plan'), press('section', held)]), selected);
    });

    it('holds one row in a list of single choice, with Shift too', () => {
        const single = { ...rules, mode: 'single' } as const;
        assert.deepStrictEqual(after([press('plan', {}, single), press('detail', { shift: true }, single)], single), ['detail']);
    });

    it('keeps the last row where one is required', () => {
        assert.deepStrictEqual(after([press('plan'), press('plan', { ctrl: true })], { ...rules, required: true }), ['plan']);
        assert.deepStrictEqual(after([press('plan'), press('plan', { ctrl: true })]), []);
    });

    it('selects the row last used where one is required and the selection leaves', () => {
        assert.deepStrictEqual(after([press('detail'), Action.Replaced({ ids: [] })], { ...rules, required: true }), ['detail']);
    });
});

describe('box', () => {
    const covered = (ids: readonly string[], combine: 'replace' | 'add' | 'invert') => Action.Covered({ ids, combine });

    it.each([
        { combine: 'replace' as const, selected: ['plan'] },
        { combine: 'add' as const, selected: ['plan', 'section'] },
        { combine: 'invert' as const, selected: ['plan', 'section'] },
    ])('that shrinks to one row leaves $selected by $combine', ({ combine, selected }) => {
        assert.deepStrictEqual(after([press('section'), covered(['plan', 'section', 'elevation'], combine), covered(['plan'], combine), Action.Settled()]), selected);
    });

    it('puts back what it began with', () => {
        assert.deepStrictEqual(after([press('section'), covered(['plan', 'detail'], 'replace'), Action.Restored()]), ['section']);
    });
});

it('keeps a selected row a filter hides, and drops one that left', () => {
    const state = Array.reduce([press('schedule'), press('plan', { meta: true }), press('detail', { meta: true })], ListSelection.empty, (held, action) => ListSelection.apply(held, action, rules));
    const filtered = ListSelection.apply(state, Action.Reconciled(), { ...rules, ids: ['plan'], exists: (id) => id === 'detail' });

    assert.deepStrictEqual(listed(filtered), ['plan', 'detail']);
});

it('selects no more rows than its limit, first come first', () => {
    assert.deepStrictEqual(after([press('detail'), Action.All()], { ...rules, limit: 3 }), ['plan', 'section', 'detail']);
});
