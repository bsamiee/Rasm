import type { Data } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type PageCondition = Data.TaggedEnum<Record<'Announced' | 'Attached' | 'Detached' | 'Located', { readonly value: string }>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const PageCondition = {
    observe: (condition: PageCondition): void => {
        const { promise, resolve, reject } = Promise.withResolvers<void>();
        const readAlerts = () =>
            document
                .querySelectorAll('[role=alert], [aria-live=assertive], [role=dialog] h4')
                .values()
                .filter((node) => node.checkVisibility())
                .map((node) => node.textContent.trim())
                .filter((text) => text.length > 0);
        const initialAlerts = new Set(readAlerts());
        const isMet = {
            Announced: () => {
                const matchingNodes = () =>
                    new Set(
                        document
                            .querySelectorAll('[role=status], [aria-live]')
                            .values()
                            .filter((node) => node.textContent.trim() === condition.value),
                    );
                const state = { staleNodes: matchingNodes() };
                return () => {
                    const currentNodes = matchingNodes();
                    state.staleNodes = state.staleNodes.intersection(currentNodes);
                    return currentNodes.size > state.staleNodes.size;
                };
            },
            Attached: () => () => document.querySelector(condition.value) !== null,
            Detached: () => () => document.querySelector(condition.value) === null,
            Located: () => {
                const pattern = new URLPattern({ pathname: condition.value });
                return () => pattern.test(location.href);
            },
        }[condition._tag]();
        const check = () =>
            isMet()
                ? resolve()
                : readAlerts()
                      .filter((text) => !initialAlerts.has(text))
                      .forEach((text) => reject(new Error(text)));
        const observer = new MutationObserver(check);
        observer.observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true });
        check();
        Object.assign(globalThis, { pageCondition: promise.finally(() => observer.disconnect()) });
    },
    result: (): unknown => Reflect.get(globalThis, 'pageCondition'),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PageCondition };
