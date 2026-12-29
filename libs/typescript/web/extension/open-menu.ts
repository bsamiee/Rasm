import { Array, Effect, MutableRef, Semaphore, UndefinedOr } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

type MenuItem<E, R> = chrome.contextMenus.CreateProperties & { readonly id: string; readonly parentId?: never; readonly onclick?: never; readonly children?: readonly MenuItem<E, R>[]; readonly pick?: (info: chrome.contextMenus.OnClickData, tab: chrome.tabs.Tab | undefined) => Effect.Effect<unknown, E, R> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const rowsOf = <E, R>(items: readonly MenuItem<E, R>[], parent: Pick<chrome.contextMenus.CreateProperties, 'contexts' | 'parentId'> = {}): readonly { readonly row: chrome.contextMenus.CreateProperties; readonly pick: MenuItem<E, R>['pick'] }[] =>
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
    const initial = rowsOf(fit(items, overflow));
    const rowsRef = MutableRef.make(initial);
    const turn = yield* Semaphore.make(1);
    const replace = Effect.fnUntraced(function* (next: () => typeof initial) {
        const rows = MutableRef.updateAndGet(rowsRef, next);
        yield* ExtensionError.call('menu', () => browser.contextMenus.removeAll());
        yield* Effect.forEach(rows, ({ row }) => createRow(row), { discard: true });
    }, turn.withPermit);
    yield* listen(browser.contextMenus.onClicked, (info, tab) =>
        Array.findFirst(MutableRef.get(rowsRef), ({ row }) => row.id === info.menuItemId).pipe(
            Effect.fromOption,
            Effect.flatMap(({ pick }) => pick?.(info, tab) ?? Effect.void),
        ),
    );
    yield* replace(() => initial);
    return { update: (nextItems: readonly MenuItem<E, R>[]) => replace(() => rowsOf(fit(nextItems, overflow))) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openMenu };
