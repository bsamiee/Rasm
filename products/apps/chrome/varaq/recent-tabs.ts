import { ExtensionError } from '@rasm/web-extension/errors';
import { listen } from '@rasm/web-extension/listen';
import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Array, Effect, Number, Option, Order, Record, Schema, Struct, SynchronizedRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Change = Schema.TaggedUnion({ Activated: Struct.Record(['tabId', 'windowId'], Schema.Int), Focused: Struct.Record(['windowId'], Schema.Int), Removed: Struct.Record(['tabId'], Schema.Int), Replaced: Struct.Record(['removed', 'added'], Schema.Int) });

class RecentTabs extends Schema.Class<RecentTabs, { readonly brand: unique symbol }>('RecentTabs')({ visited: Schema.Array(Schema.Int), active: Schema.Record(Schema.String, Schema.Int), focused: Schema.optionalKey(Schema.Int) }) {
    static readonly Change = Change;

    static readonly of = (changes: readonly (typeof Change.Type)[]): RecentTabs => changes.reduce((recent, change) => recent.record(change), new RecentTabs({ visited: [], active: {} }));

    record(change: typeof Change.Type): RecentTabs {
        const visit = (tabId: number) => ({ visited: [tabId, ...this.visited.filter((visited) => visited !== tabId)] });
        return new RecentTabs({
            ...this,
            ...Change.match(change, {
                Activated: ({ tabId, windowId }) => ({ active: { ...this.active, [windowId]: tabId }, ...(windowId === this.focused && visit(tabId)) }),
                Focused: ({ windowId }) => ({ focused: windowId, ...Option.getOrUndefined(Option.map(Record.get(this.active, `${windowId}`), visit)) }),
                Removed: ({ tabId }) => ({ active: Record.filter(this.active, (active) => active !== tabId), visited: this.visited.filter((visited) => visited !== tabId) }),
                Replaced: ({ removed, added }) => ({ active: Record.map(this.active, (active) => (active === removed ? added : active)), visited: this.visited.map((visited) => (visited === removed ? added : visited)) }),
            }),
        });
    }

    order<T extends Pick<chrome.tabs.Tab, 'id' | 'lastAccessed'>>(tabs: readonly T[], hostTabId: number | undefined): readonly T[] {
        const positions = new Map<number | undefined, number>(this.visited.map((tabId, position) => [tabId, position])).set(hostTabId, -1);
        return Array.sortWith(tabs, ({ id = Infinity, lastAccessed }) => [positions.get(id) ?? Infinity, -lastAccessed, id] as const, Order.Tuple([Number.Order, Number.Order, Number.Order]));
    }

    step<T extends Pick<chrome.tabs.Tab, 'id' | 'lastAccessed'>>(tabs: readonly T[], hostTabId: number, delta: number): Option.Option<T> {
        return Option.fromUndefinedOr(RecentTabs.cycle(this.order(tabs, hostTabId), delta, ({ id }) => id === hostTabId));
    }

    static readonly cycle = <A>(ordered: readonly A[], delta: number, isHost: (item: A) => boolean) => Array.match(ordered, { onEmpty: () => undefined, onNonEmpty: (items) => items.at((delta - (delta > 0 && !isHost(items[0]) ? 1 : 0)) % items.length) });

    static readonly activate = ({ id = browser.tabs.TAB_ID_NONE, windowId }: Pick<chrome.tabs.Tab, 'id' | 'windowId'>) => Promise.all([browser.tabs.update(id, { active: true }), browser.windows.update(windowId, { focused: true })]);

    static readonly track = Effect.gen(function* () {
        const storage = new ExtensionStorage({ area: 'session', schema: Schema.Struct({ recent: Schema.optionalKey(RecentTabs) }) });
        const recentRef = yield* SynchronizedRef.make(Option.none<RecentTabs>());
        const sampleActiveTabs = ExtensionError.call('active tabs', () => Promise.all([browser.tabs.query({ active: true, windowType: 'normal' }), browser.windows.getLastFocused({ windowTypes: ['normal'] })])).pipe(
            Effect.map(([tabs, { id = browser.windows.WINDOW_ID_NONE }]) => RecentTabs.of([...tabs.map(({ id: tabId = browser.tabs.TAB_ID_NONE, windowId }) => Change.cases.Activated.make({ tabId, windowId })), Change.cases.Focused.make({ windowId: id })])),
        );
        const readStored = Effect.flatMap(storage.get, ({ recent }) => (recent === undefined ? sampleActiveTabs : Effect.succeed(recent)));
        const update = (change?: typeof Change.Type) =>
            SynchronizedRef.modifyEffect(
                recentRef,
                Effect.fnUntraced(function* (current) {
                    const previous = yield* Option.match(current, { onNone: () => readStored, onSome: Effect.succeed<RecentTabs> });
                    const recent = change === undefined ? previous : previous.record(change);
                    yield* recent === previous ? Effect.void : storage.set({ recent });
                    return [recent, Option.some(recent)] as const;
                }),
            );
        const { onActivated, onRemoved, onReplaced } = browser.tabs;
        yield* listen(onActivated, (activated) => update(Change.cases.Activated.make(activated)));
        yield* listen(onRemoved, (tabId) => update(Change.cases.Removed.make({ tabId })));
        yield* listen(onReplaced, (added, removed) => update(Change.cases.Replaced.make({ added, removed })));
        yield* listen(browser.windows.onFocusChanged, (windowId) => (windowId === browser.windows.WINDOW_ID_NONE ? Effect.void : update(Change.cases.Focused.make({ windowId }))), { windowTypes: ['normal'] });
        return { recent: update() } as const;
    });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecentTabs };
