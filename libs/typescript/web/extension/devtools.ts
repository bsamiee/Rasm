import type { Data } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type DevToolsWant = Data.TaggedEnum<Record<'Said' | 'Present' | 'Absent' | 'Item', { readonly value: string }>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const observeDevTools = (key: string, want: DevToolsWant) => {
    const { promise, resolve, reject } = Promise.withResolvers<void>();
    const raised = () =>
        document
            .querySelectorAll('[role=alert], [aria-live=assertive], [role=dialog] h4')
            .values()
            .filter((node) => node.checkVisibility())
            .map((node) => node.textContent.trim())
            .filter((text) => text.length > 0);
    const before = new Set(raised());
    const satisfied = {
        Said: () => {
            const showing = () =>
                new Set(
                    document
                        .querySelectorAll('[role=status], [aria-live]')
                        .values()
                        .filter((node) => node.textContent.trim() === want.value),
                );
            const held = { stale: showing() };
            return () => {
                const shown = showing();
                held.stale = held.stale.intersection(shown);
                return shown.size > held.stale.size;
            };
        },
        Present: () => () => document.querySelector(want.value) !== null,
        Absent: () => () => document.querySelector(want.value) === null,
        Item: () => {
            const pattern = new URLPattern({ pathname: want.value });
            return () => pattern.exec(location.href)?.pathname.groups['item'] !== undefined;
        },
    }[want._tag]();
    const check = () =>
        satisfied()
            ? resolve()
            : raised()
                  .filter((text) => !before.has(text))
                  .forEach((text) => reject(new Error(text)));
    const observer = new MutationObserver(check);
    observer.observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true });
    check();
    Object.assign(globalThis, { [key]: promise.finally(() => observer.disconnect()) });
};
const readDevTools = (key: string): unknown => {
    const result: unknown = Reflect.get(globalThis, key);
    Reflect.deleteProperty(globalThis, key);
    return result;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { type DevToolsWant, observeDevTools, readDevTools };
