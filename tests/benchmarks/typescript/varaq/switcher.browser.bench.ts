import { Workload } from '@rasm/bench/workload';
import { switcherPanel } from '@rasm/varaq/switcher/panel';
import theme from '@rasm/varaq/theme.config';
import { Array, Effect, Fiber, Function, MutableRef, Option, Predicate, Record, Result } from 'effect';
import { assert, describe, it, vi } from 'vitest';
import '@rasm/varaq/switcher/page.css';

// --- [VALUES] --------------------------------------------------------------------------

const EPOCH = 1_760_000_000_000;
const QUERY = 'design';

// --- [OPERATIONS] ----------------------------------------------------------------------

const element = <E extends HTMLElement>(selector: string) => Option.getOrThrow(Option.fromNullishOr(document.querySelector<E>(selector)));

const waitForCards = (count: number, signal: AbortSignal) =>
    Effect.callback<void>((resume) => {
        const settle = () => (document.querySelector('.tab-position')?.textContent.endsWith(`/${count}`) === true ? resume(disconnect) : undefined);
        const observer = new MutationObserver(settle);
        const disconnect = Effect.sync(() => observer.disconnect());
        observer.observe(document.body, { subtree: true, childList: true, characterData: true });
        settle();
        return disconnect;
    }).pipe(
        Effect.map(() => ({ count, titles: Array.fromIterable(document.querySelectorAll('.card-title')).map(({ textContent }) => textContent), height: element('.panel').offsetHeight })),
        (drawn) => Effect.runPromise(drawn, { signal }),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const tabsOf = (count: number) =>
    Array.makeBy(count, (index) => ({
        id: index + 1,
        index,
        windowId: 1,
        title: index % 10 === 0 ? `Design Tokens ${index}` : `Catalog Entry ${index}`,
        url: index % 10 === 0 ? `https://system.example.com/tokens/${index}` : `https://catalog-${index % 19}.example.org/item/${index}`,
        pinned: false,
        audible: index % 50 === 0,
        discarded: index % 3 === 0,
        frozen: false,
        active: index === 0,
        groupId: -1,
        splitViewId: -1,
        lastAccessed: EPOCH - index * 1000,
    }));

const installChrome = () => {
    const open = MutableRef.make<readonly ReturnType<typeof tabsOf>[number][]>([]);
    const event = { addListener: Function.constVoid, removeListener: Function.constVoid };
    const events = Record.fromIterableWith(['onActivated', 'onAttached', 'onCreated', 'onDetached', 'onMoved', 'onRemoved', 'onReplaced', 'onUpdated'], (name) => [name, event]);
    vi.stubGlobal('browser', {
        extension: { inIncognitoContext: false },
        i18n: { getMessage: (key: string) => key },
        tabs: {
            TAB_ID_NONE: -1,
            SPLIT_VIEW_ID_NONE: -1,
            query: () => Promise.resolve(MutableRef.get(open)),
            getCurrent: () => Promise.resolve({ id: 1 }),
            connect: (_tabId: number, { name }: { readonly name: string }) => {
                const listeners = new Set<(message: unknown) => void>();
                return {
                    name,
                    onMessage: { addListener: (listener: (message: unknown) => void) => listeners.add(listener), removeListener: (listener: (message: unknown) => void) => listeners.delete(listener) },
                    onDisconnect: event,
                    postMessage: (message: unknown) => (Predicate.isTagged('Painted')(message) ? listeners.forEach((listener) => listener({ typed: '' })) : undefined),
                    disconnect: Function.constVoid,
                };
            },
            ...events,
        },
        tabGroups: { query: () => Promise.resolve([]), onUpdated: event },
        runtime: {
            getURL: () => 'data:image/gif;base64,R0lGODlhAQABAAAAACwAAAAAAQABAAA=',
            connect: ({ name }: { readonly name: string }) => ({
                name,
                onMessage: {
                    addListener: (listener: (message: unknown) => void) =>
                        Effect.runFork(
                            Effect.andThen(
                                Effect.yieldNow,
                                Effect.sync(() => listener({ _tag: 'Init', css: '', recent: { visited: [], active: {} }, isHeld: false, delta: 1 })),
                            ),
                        ),
                    removeListener: Function.constVoid,
                },
                onDisconnect: event,
                postMessage: Function.constVoid,
                disconnect: Function.constVoid,
            }),
        },
    });
    return open;
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/varaq', () => {
    it('opening the switcher and typing into it', async ({ bench, signal, onTestFinished }) => {
        const style = document.createElement('style');
        style.textContent = Result.getOrThrow(theme.toCss({ declarations: 'unregistered' }));
        document.head.prepend(style);
        onTestFinished(() => style.remove());
        const open = installChrome();
        const switcherFiber = MutableRef.make(Effect.runFork(Effect.void));
        const close = () => switcherFiber.pipe(MutableRef.get, Fiber.interrupt, Effect.runPromise);
        onTestFinished(close);
        const show = (tabs: readonly ReturnType<typeof tabsOf>[number][]) => {
            MutableRef.set(open, tabs);
            MutableRef.set(switcherFiber, switcherPanel.pipe(Effect.scoped, Effect.ignoreCause({ log: 'Error' }), Effect.runFork));
            return waitForCards(tabs.length, signal);
        };
        await Workload.measure(
            bench,
            [100, 1000].map((count) => [count, { count, tabs: tabsOf(count) }] as const),
            (workload) => [
                workload('switcher.open tabs', {
                    beforeEach: close,
                    work: ({ tabs }) => show(tabs),
                    verify: ({ titles, height }) => {
                        assert.include(titles, 'Catalog Entry 1');
                        assert.isAbove(height, 0);
                    },
                    digest: ({ count, titles }) => [count, titles],
                }),

                workload('switcher.type tabs', {
                    beforeEach: ({ tabs }) =>
                        close()
                            .then(() => show(tabs))
                            .then(Function.constVoid),
                    work: ({ count }) => {
                        const input = element<HTMLInputElement>('.query-input');
                        input.value = QUERY;
                        input.dispatchEvent(new InputEvent('input', { bubbles: true, data: QUERY }));
                        return waitForCards(count / 10, signal);
                    },
                    verify: ({ titles }) => assert.isTrue(Array.isReadonlyArrayNonEmpty(titles) && titles.every((title) => title.startsWith('Design Tokens'))),
                    digest: ({ count, titles }) => [count, titles],
                }),
            ],
        );
    });
});
