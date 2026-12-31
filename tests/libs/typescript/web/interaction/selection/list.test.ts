import { assert, describe, it } from '@effect/vitest';
import { ListSelection } from '@rasm/web-interaction/selection/list';
import { Array, HashSet, Number, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const { Event } = ListSelection;

// --- [FIXTURES] ------------------------------------------------------------------------

const mouse = { shift: false, ctrl: false, meta: false, pointerType: 'mouse' };
const rules = { ids: ['plan', 'section', 'elevation', 'detail', 'schedule'], behavior: 'replace' } as const;

const listed = ({ selected }: ListSelection, { ids }: Pick<Parameters<ListSelection['transition']>[1], 'ids'> = rules) => ids.filter((id) => HashSet.has(selected, id));
const press = (id: string, held: Partial<Parameters<typeof ListSelection.ofPress>[1]> = {}, given: Parameters<ListSelection['transition']>[1] = rules) => ListSelection.ofPress(id, { ...mouse, ...held }, given);

const selectedAfter = (events: readonly (typeof Event.Type)[], given: Parameters<ListSelection['transition']>[1] = rules) =>
    listed(
        Array.reduce(events, ListSelection.empty, (state, event) => state.transition(event, given)),
        given,
    );

// --- [TESTS] ---------------------------------------------------------------------------

describe('extension', () => {
    it('turns around its anchor and takes back what the last one added', () => {
        assert.deepStrictEqual(selectedAfter([press('elevation'), press('schedule', { shift: true }), press('section', { shift: true })]), ['section', 'elevation']);
    });

    it.each([
        { by: 'Shift', held: { shift: true }, selected: ['elevation', 'detail'] },
        { by: 'Shift and Ctrl', held: { shift: true, ctrl: true }, selected: ['plan', 'elevation', 'detail'] },
    ])('by $by leaves $selected of a row picked apart', ({ held, selected }) => {
        assert.deepStrictEqual(selectedAfter([press('plan'), press('elevation', { ctrl: true }), press('schedule', held), press('detail', held)]), selected);
    });

    it('fills from its anchor up to the limit', () => {
        assert.deepStrictEqual(selectedAfter([press('detail'), press('plan', { shift: true })], { ...rules, limit: 2 }), ['elevation', 'detail']);
    });

    it('starts at the first row still selected once its anchor was picked off', () => {
        assert.deepStrictEqual(selectedAfter([press('section'), press('schedule', { ctrl: true }), press('schedule', { ctrl: true }), press('elevation', { shift: true })]), ['section', 'elevation']);
    });

    it('starts where the pointer was last after everything was cleared', () => {
        assert.deepStrictEqual(selectedAfter([press('section'), Event.Replaced({ ids: [] }), press('elevation', { shift: true })]), ['section', 'elevation']);
    });

    it('starts at the pressed row where its anchor left the list', () => {
        const fewer = { ...rules, ids: ['plan', 'section', 'elevation'] };
        const state = ListSelection.empty.transition(press('detail'), rules).transition(Event.Reconciled({ previous: [] }), fewer);
        assert.deepStrictEqual(listed(state.transition(press('section', { shift: true }), fewer)), ['section']);
    });
});

describe('press', () => {
    it.each([
        { by: 'a mouse', held: {}, selected: ['section'] },
        { by: 'a mouse with Ctrl', held: { ctrl: true }, selected: ['plan', 'section'] },
        { by: 'a finger', held: { pointerType: 'touch' }, selected: ['plan', 'section'] },
        { by: 'a screen reader', held: { pointerType: '' }, selected: ['plan', 'section'] },
    ])('of $by on a second row leaves $selected', ({ held, selected }) => {
        assert.deepStrictEqual(selectedAfter([press('plan'), press('section', held)]), selected);
    });

    it('holds one row in a list of single choice, with Shift too', () => {
        const single = { ...rules, limit: 1 };
        assert.deepStrictEqual(selectedAfter([press('plan', {}, single), press('detail', { shift: true }, single)], single), ['detail']);
    });

    it('keeps the last row where one is required', () => {
        assert.deepStrictEqual(selectedAfter([press('plan'), press('plan', { ctrl: true })], { ...rules, required: true }), ['plan']);
        assert.deepStrictEqual(selectedAfter([press('plan'), press('plan', { ctrl: true })]), []);
    });

    it('selects the row last used where one is required and the selection leaves', () => {
        assert.deepStrictEqual(selectedAfter([press('detail'), Event.Replaced({ ids: [] })], { ...rules, required: true }), ['detail']);
    });
});

describe('box', () => {
    const covered = (ids: readonly string[], combine: 'replace' | 'add' | 'invert') => Event.Covered({ ids, combine });

    it.each([
        { combine: 'replace' as const, selected: ['plan'] },
        { combine: 'add' as const, selected: ['plan', 'section'] },
        { combine: 'invert' as const, selected: ['plan', 'section'] },
    ])('that shrinks to one row leaves $selected by $combine', ({ combine, selected }) => {
        assert.deepStrictEqual(selectedAfter([press('section'), covered(['plan', 'section', 'elevation'], combine), covered(['plan'], combine), Event.Settled()]), selected);
    });

    it('puts back what it began with', () => {
        assert.deepStrictEqual(selectedAfter([press('section'), covered(['plan', 'detail'], 'replace'), Event.Restored()]), ['section']);
    });
});

it('keeps a selected row a filter hides, and drops one that left', () => {
    const state = Array.reduce([press('schedule'), press('plan', { meta: true }), press('detail', { meta: true })], ListSelection.empty, (held, event) => held.transition(event, rules));
    const filtered = state.transition(Event.Reconciled({ previous: rules.ids }), { ...rules, ids: ['plan'], exists: (id) => id === 'detail' });
    assert.deepStrictEqual(listed(filtered), ['plan', 'detail']);
});

it('selects no more rows than its limit, first come first', () => {
    assert.deepStrictEqual(selectedAfter([press('detail'), Event.SelectedAll()], { ...rules, limit: 3 }), ['plan', 'section', 'detail']);
});

it.each([
    { by: 'a key at the row walked to', extends: ListSelection.ofMove({ id: 'schedule', shift: true, keepSelection: false }, { behavior: 'toggle' }), selected: ['plan', 'detail', 'schedule'] },
    { by: 'a press at the anchor', extends: press('schedule', { shift: true }, { ...rules, behavior: 'toggle' }), selected: ['plan', 'section', 'elevation', 'detail', 'schedule'] },
])('begins a range by $by, in a list that toggles', ({ extends: extension, selected }) => {
    const toggling = { ...rules, behavior: 'toggle' } as const;
    const walked = ['section', 'elevation', 'detail'].map((id) => ListSelection.ofMove({ id, shift: false, keepSelection: false }, toggling));
    assert.deepStrictEqual(selectedAfter([press('plan', {}, toggling), ...walked, extension], toggling), selected);
});

it.each([
    { closed: 'elevation', next: 'detail' },
    { closed: 'schedule', next: 'detail' },
])('goes from a closed $closed to its neighbour where one is required', ({ closed, next }) => {
    const left = { ...rules, ids: rules.ids.filter((id) => id !== closed), required: true };
    const state = ListSelection.empty.transition(press(closed), rules);
    assert.deepStrictEqual(listed(state.transition(Event.Reconciled({ previous: rules.ids }), left), left), [next]);
});

it('goes to the first row it may take where one is required and a locked one was pressed', () => {
    assert.deepStrictEqual(selectedAfter([press('section'), press('elevation')], { ...rules, required: true, isLocked: (id) => id === 'elevation' }), ['plan']);
});

it.prop(
    'holds its limit, keeps a locked row as it was and is never empty where one is required, whatever a person does',
    {
        events: Schema.Array(Schema.Struct({ does: Schema.Literals(['replace', 'toggle', 'extend', 'cover', 'add', 'invert', 'restore', 'all', 'walk']), id: Schema.Literals(rules.ids), other: Schema.Literals(rules.ids) })).check(Schema.isMinLength(4), Schema.isMaxLength(12)),
        limit: Schema.Literals([2, 3, 5]),
        chosen: Schema.Boolean,
    },
    ({ events, limit, chosen }) => {
        const held = { ...rules, limit, required: true, isLocked: (id: string) => id === 'elevation' };
        const first = ListSelection.make({ ...ListSelection.empty, selected: HashSet.fromIterable(chosen ? ['elevation'] : ['plan']) });
        Array.scan(events, first, (state: ListSelection, { does, id, other }) => {
            const event = {
                replace: Event.Replaced({ ids: [id] }),
                toggle: Event.Toggled({ ids: [id, other] }),
                extend: Event.Extended({ id, isAdditive: true, from: 'focus' }),
                cover: Event.Covered({ ids: [id, other], combine: 'replace' }),
                add: Event.Covered({ ids: [id], combine: 'add' }),
                invert: Event.Covered({ ids: rules.ids, combine: 'invert' }),
                restore: Event.Restored(),
                all: Event.SelectedAll(),
                walk: Event.Focused({ id }),
            }[does];
            return state.transition(event, held);
        }).forEach(({ selected }) => {
            assert.strictEqual(HashSet.has(selected, 'elevation'), chosen);
            assert.isTrue(Number.between(HashSet.size(selected), { minimum: 1, maximum: limit }));
        });
    },
);
