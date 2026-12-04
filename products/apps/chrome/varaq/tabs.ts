import { Array, Clock, Effect, Order, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const current = Effect.map(
    Effect.promise(() => browser.tabs.query({ active: true, lastFocusedWindow: true, windowType: 'normal' })),
    ([tab]) => tab,
);

const Tabs = {
    current,
    visit: Effect.gen(function* () {
        const visited = yield* current;
        const now = yield* Clock.currentTimeMillis;
        yield* Effect.promise(() => browser.storage.session.set(Record.fromIterableWith(Array.fromNullishOr(visited), ({ id }) => [`${id}`, now])));
    }),
    recent: (host: number) =>
        Effect.map(
            Effect.promise(() => Promise.all([browser.tabs.query({ windowType: 'normal' }), browser.storage.session.get<Record<string, number>>()])),
            ([tabs, visits]) => Array.sortWith(tabs, ({ id = host, lastAccessed }) => [id === host, visits[id] ?? 0, lastAccessed] as const, Order.flip(Order.Tuple([Order.Boolean, Order.Number, Order.Number]))),
        ),
    activate: ({ id = browser.tabs.TAB_ID_NONE, windowId }: chrome.tabs.Tab) => Effect.promise(() => Promise.all([browser.tabs.update(id, { active: true }), browser.windows.update(windowId, { focused: true })])),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Tabs };
