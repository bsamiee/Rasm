import { Array, Effect, Semaphore, UndefinedOr } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

type MenuItem<E, R> = chrome.contextMenus.CreateProperties & { readonly id: string; readonly parentId?: never; readonly onclick?: never; readonly children?: readonly MenuItem<E, R>[]; readonly pick?: (info: chrome.contextMenus.OnClickData, tab: chrome.tabs.Tab | undefined) => Effect.Effect<unknown, E, R> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const rowsOf = <E, R>(items: readonly MenuItem<E, R>[], parent: Pick<chrome.contextMenus.CreateProperties, 'contexts' | 'parentId'> = {}): readonly { readonly row: chrome.contextMenus.CreateProperties & { readonly id: string }; readonly pick: MenuItem<E, R>['pick'] }[] =>
    items.flatMap(({ children = [], pick, ...item }) => {
        const row = { ...parent, ...item };
        return [{ row, pick }, ...rowsOf(children, { contexts: row.contexts, parentId: item.id })];
    });

const createRow = (row: chrome.contextMenus.CreateProperties) =>
    Effect.callback<void, ExtensionError>((resume) => {
        browser.contextMenus.create(row, () => {
            resume(UndefinedOr.match(browser.runtime.lastError, { onUndefined: () => Effect.void, onDefined: ({ message = 'no reason' }) => Effect.fail(ExtensionError.of({ _tag: 'Refused', detail: message }, `menu item ${row.id}`)) }));
        });
    });

const fit = <E, R>(items: readonly MenuItem<E, R>[], title: string): readonly MenuItem<E, R>[] => {
    const itemsWithContexts = items.map(({ contexts = ['action'], ...item }) => ({ ...item, contexts }));
    const overflowItems = itemsWithContexts.filter(({ contexts }) => contexts.includes('action') || contexts.includes('all')).slice(browser.contextMenus.ACTION_MENU_TOP_LEVEL_LIMIT - 1);
    const overflow = new Set(overflowItems);
    return Array.isReadonlyArrayNonEmpty(overflowItems) && overflow.size > 1 ? [...itemsWithContexts.filter((item) => !overflow.has(item)), { id: 'overflow', title, contexts: Array.dedupe(Array.flatMap(overflowItems, ({ contexts }) => contexts)), children: overflowItems }] : itemsWithContexts;
};

const openMenu = Effect.fn('openMenu')(function* <E = never, R = never>(items: readonly MenuItem<E, R>[], { overflow = '…' }: { readonly overflow?: string } = {}) {
    const handlers = new Map<chrome.contextMenus.OnClickData['menuItemId'], MenuItem<E, R>['pick']>();
    const turn = yield* Semaphore.make(1);
    const update = Effect.fnUntraced(function* (next: readonly MenuItem<E, R>[]) {
        yield* ExtensionError.call('menu', () => browser.contextMenus.removeAll());
        handlers.clear();
        yield* Effect.forEach(rowsOf(fit(next, overflow)), ({ row, pick }) => Effect.map(createRow(row), () => handlers.set(row.id, pick)), { discard: true });
    }, turn.withPermit);
    yield* listen(browser.contextMenus.onClicked, (info, tab) => handlers.get(info.menuItemId)?.(info, tab) ?? Effect.void);
    yield* update(items);
    return { update };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openMenu };
