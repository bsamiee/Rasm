import { assert, it } from '@effect/vitest';
import { RecentTabs } from '@rasm/varaq/recent-tabs';
import { Array, Number, Option, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { Activated, Focused, Removed, Replaced } = RecentTabs.Change.cases;

const tabsOf = (ids: readonly number[]) => ids.map((id) => ({ id, lastAccessed: 0 }));

const looksOf = (changes: readonly (typeof RecentTabs.Change.Type)[]) =>
    changes.reduce<{ readonly active: ReadonlyMap<number, number>; readonly focused: number | undefined; readonly looks: readonly number[] }>(
        ({ active, focused, looks }, change) =>
            RecentTabs.Change.match(change, {
                Activated: ({ tabId, windowId }) => ({ focused, active: new Map([...active, [windowId, tabId]]), looks: windowId === focused ? [...looks, tabId] : looks }),
                Focused: ({ windowId }) => ({ active, focused: windowId, looks: [...looks, ...Array.fromNullishOr(active.get(windowId))] }),
                Removed: ({ tabId }) => ({ focused, active: new Map([...active].filter(([, activeId]) => activeId !== tabId)), looks: looks.filter((look) => look !== tabId) }),
                Replaced: ({ removed, added }) => ({ focused, active: new Map([...active].map(([windowId, activeId]) => [windowId, activeId === removed ? added : activeId])), looks: looks.map((look) => (look === removed ? added : look)) }),
            }),
        { active: new Map(), focused: undefined, looks: [] },
    ).looks;

// --- [FIXTURES] ------------------------------------------------------------------------

const Id = Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 6 }));
const Window = Schema.Int.check(Schema.isBetween({ minimum: 10, maximum: 12 }));

// --- [TESTS] ---------------------------------------------------------------------------

it('lists a tab by the last time its person looked at it, in the window they were in', () => {
    const recent = RecentTabs.of([
        Activated.make({ tabId: 1, windowId: 10 }),
        Focused.make({ windowId: 10 }),
        Activated.make({ tabId: 3, windowId: 20 }),
        Activated.make({ tabId: 2, windowId: 10 }),
        Focused.make({ windowId: 20 }),
        Activated.make({ tabId: 4, windowId: 20 }),
        Activated.make({ tabId: 6, windowId: 30 }),
        Activated.make({ tabId: 1, windowId: 10 }),
        Focused.make({ windowId: 10 }),
        Replaced.make({ removed: 2, added: 7 }),
    ]);
    const tabs = [
        { id: 1, lastAccessed: 0 },
        { id: 4, lastAccessed: 0 },
        { id: 6, lastAccessed: 100 },
        { id: 5, lastAccessed: 900 },
        { id: 8, lastAccessed: 100 },
        { id: 7, lastAccessed: 0 },
    ];

    assert.deepStrictEqual(recent.order(tabs, 4).map(Struct.get('id')), [4, 1, 7, 5, 6, 8]);
});

it.prop(
    'agrees with a log of every look, whatever tabs and windows do',
    { changes: Schema.Array(Schema.Union([Schema.Struct({ ...Activated.fields, tabId: Id, windowId: Window }), Schema.Struct({ ...Focused.fields, windowId: Window }), Schema.Struct({ ...Removed.fields, tabId: Id })])), host: Id, ids: Schema.Array(Id) },
    ({ changes, host, ids }) => {
        const looks = looksOf(changes);
        const tabs = tabsOf(Array.dedupe([host, ...ids]));
        const byLastLook = tabs.toSorted((one, other) => Number.Order(one.id === host ? 0 : 1, other.id === host ? 0 : 1) || Number.Order(looks.lastIndexOf(other.id), looks.lastIndexOf(one.id)) || Number.Order(one.id, other.id));

        assert.deepStrictEqual(RecentTabs.of(changes).order(tabs, host), byLastLook);
    },
);

it.each([
    { delta: 1, host: 1, expected: Option.some(2) },
    { delta: 3, host: 1, expected: Option.some(1) },
    { delta: -1, host: 1, expected: Option.some(3) },
    { delta: -4, host: 1, expected: Option.some(3) },
    { delta: 1, host: 9, expected: Option.some(1) },
    { delta: -1, host: 9, expected: Option.some(3) },
])('steps $delta from tab $host among tabs 1, 2 and 3', ({ delta, host, expected }) => {
    const recent = RecentTabs.of([Focused.make({ windowId: 10 }), ...[3, 2, 1].map((tabId) => Activated.make({ tabId, windowId: 10 }))]);

    assert.deepStrictEqual(Option.map(recent.step(tabsOf([3, 1, 2]), host, delta), Struct.get('id')), expected);
});

it('steps nowhere where no tab is open', () => {
    assert.deepStrictEqual(RecentTabs.of([]).step([], 1, 1), Option.none());
});
