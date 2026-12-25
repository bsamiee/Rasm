import { Array, Effect, MutableRef, Semaphore, UndefinedOr } from 'effect';
import { ExtensionError } from '#/errors';
import { listen } from '#/listen';

// --- [TYPES] ---------------------------------------------------------------------------

type MenuItem<E, R> = chrome.contextMenus.CreateProperties & { readonly id: string; readonly parentId?: never; readonly onclick?: never; readonly children?: readonly MenuItem<E, R>[]; readonly pick?: (info: chrome.contextMenus.OnClickData, tab: chrome.tabs.Tab | undefined) => Effect.Effect<unknown, E, R> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const rowsOf = <E, R>(items: readonly MenuItem<E, R>[], parent: Pick<chrome.contextMenus.CreateProperties, 'contexts' | 'parentId'> = {}): readonly (Pick<MenuItem<E, R>, 'id' | 'pick'> & { readonly row: chrome.contextMenus.CreateProperties })[] =>
    items.flatMap(({ children = [], pick, ...item }) => {
        const row = { ...parent, ...item };
        return [{ id: item.id, ...(pick && { pick }), row }, ...rowsOf(children, { contexts: row.contexts, parentId: item.id })];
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
    return Array.isReadonlyArrayNonEmpty(overflowItems) && overflowItems.length > 1 ? [...itemsWithContexts.filter((item) => !overflowItems.includes(item)), { id: 'overflow', title, contexts: Array.dedupe(Array.flatMap(overflowItems, ({ contexts }) => contexts)), children: overflowItems }] : itemsWithContexts;
};

const openMenu = Effect.fn('openMenu')(function* <E = never, R = never>(items: readonly MenuItem<E, R>[], { overflow = '…' }: { readonly overflow?: string } = {}) {
    const rowsRef = MutableRef.make(rowsOf(items));
    const turn = yield* Semaphore.make(1);
    const update = Effect.fnUntraced(function* (nextItems: readonly MenuItem<E, R>[]) {
        const rows = rowsOf(fit(nextItems, overflow));
        MutableRef.set(rowsRef, rows);
        yield* ExtensionError.call('menu', () => browser.contextMenus.removeAll());
        yield* Effect.forEach(rows, ({ row }) => createRow(row), { discard: true });
    }, turn.withPermit);
    yield* listen(browser.contextMenus.onClicked, (info, tab) =>
        Array.findFirst(MutableRef.get(rowsRef), ({ id }) => id === info.menuItemId).pipe(
            Effect.fromOption,
            Effect.flatMap(({ pick }) => pick?.(info, tab) ?? Effect.void),
        ),
    );
    yield* update(items);
    return { update };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openMenu };
