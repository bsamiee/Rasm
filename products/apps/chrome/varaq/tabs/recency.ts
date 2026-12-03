import { Array, Clock, Context, Effect, Layer, Option, Order, Record, Schema } from 'effect';
import { SwitchError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

interface Card {
    readonly tab: chrome.tabs.Tab & { readonly id: number };
    readonly group: Option.Option<chrome.tabGroups.TabGroup>;
}

// --- [MODELS] --------------------------------------------------------------------------

const Visits = Schema.Record(Schema.String, Schema.Finite);

// --- [SERVICES] ------------------------------------------------------------------------

class Recency extends Context.Service<
    Recency,
    {
        readonly visited: Effect.Effect<void, SwitchError>;
        readonly moved: (from: number, to: number) => Effect.Effect<void>;
        readonly left: (tabId: number) => Effect.Effect<void>;
        readonly cards: (current: number) => Effect.Effect<Array.NonEmptyReadonlyArray<Card>, SwitchError | Schema.SchemaError>;
    }
>()('@rasm/varaq/tabs/recency') {
    static readonly layer = Layer.sync(Recency, () => Recency.of({ visited, moved, left, cards }));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [TABS]

const queried = (query: chrome.tabs.QueryInfo) =>
    Effect.tryPromise({ try: () => browser.tabs.query({ ...query, windowType: 'normal' }), catch: SwitchError.of({ _tag: 'Gone' }, 'tabs') }).pipe(Effect.map((tabs) => tabs.filter((tab): tab is Card['tab'] => tab.id !== undefined && tab.id !== browser.tabs.TAB_ID_NONE)));

const active = (window: Pick<chrome.tabs.QueryInfo, 'lastFocusedWindow' | 'windowId'>) => Effect.map(queried({ ...window, active: true }), Array.head);

// --- [VISITS]

const stored = <A>(call: (area: chrome.storage.SessionStorageArea) => Promise<A>) => Effect.tryPromise({ try: () => call(browser.storage.session), catch: SwitchError.of({ _tag: 'Gone' }, 'visits') });

const visited = Effect.gen(function* () {
    const tab = yield* active({ lastFocusedWindow: true });
    const now = yield* Clock.currentTimeMillis;
    yield* stored((area) => area.set(Record.fromIterableWith(Option.toArray(tab), ({ id }) => [`${id}`, now])));
});

const moved = Effect.fnUntraced(function* (from: number, to: number) {
    const visit = yield* stored((area) => area.get(`${from}`));
    yield* stored((area) => Promise.all([area.set(Record.mapKeys(visit, () => `${to}`)), area.remove(`${from}`)]));
}, Effect.orDie);

const left = (tabId: number) => stored((area) => area.remove(`${tabId}`)).pipe(Effect.orDie);

// --- [CARDS]

const cards = Effect.fnUntraced(function* (current: number) {
    const [tabs, visits, groups] = yield* Effect.all(
        [
            queried({}),
            stored((area) => area.get(null)).pipe(Effect.flatMap(Schema.decodeUnknownEffect(Visits))),
            Effect.tryPromise({ try: () => browser.tabGroups.query({}), catch: SwitchError.of({ _tag: 'Gone' }, 'tab groups') }),
        ],
        { concurrency: 'unbounded' },
    );
    const grouped = new Map(groups.map((group) => [group.id, group]));
    const ordered = Array.sortWith(
        tabs.map((tab): Card => ({ tab, group: Option.fromUndefinedOr(grouped.get(tab.groupId)) })),
        ({ tab }) => ({ current: tab.id === current, visit: Record.get(visits, `${tab.id}`), accessed: tab.lastAccessed }),
        Order.flip(Order.Struct({ current: Order.Boolean, visit: Option.makeOrder(Order.Number), accessed: Order.Number })),
    );
    return Array.isArrayNonEmpty(ordered) ? ordered : yield* SwitchError.of({ _tag: 'Gone' }, 'tabs')();
});

const neighbor = (among: Array.NonEmptyReadonlyArray<Card>, from: number, by: number): Card => Array.rotate(among, -(from < 0 && by < 0 ? by : from + by))[0];

const activate = ({ tab }: Card): Effect.Effect<void, SwitchError> =>
    Effect.tryPromise({ try: () => Promise.all([browser.tabs.update(tab.id, { active: true }), browser.windows.update(tab.windowId, { focused: true })]), catch: SwitchError.of({ _tag: 'Gone' }, `tab ${tab.id}`) }).pipe(Effect.asVoid);

// --- [EXPORTS] -------------------------------------------------------------------------

export { activate, active, type Card, neighbor, Recency };
