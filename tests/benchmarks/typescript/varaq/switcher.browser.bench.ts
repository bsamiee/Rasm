import '@rasm/varaq/switcher/page.css';
import { Workload } from '@rasm/bench/workload';
import { Rank } from '@rasm/varaq/rank';
import { Switcher } from '@rasm/varaq/switcher/view';
import { Array, Effect, Function, Option } from 'effect';
import { assert, describe, it, vi } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const EPOCH = 1_760_000_000_000;
const QUERY = 'design';

// --- [OPERATIONS] ----------------------------------------------------------------------

const element = <E extends HTMLElement>(selector: string) => Option.getOrThrow(Option.fromNullishOr(document.querySelector<E>(selector)));

const drawn = (count: number) =>
    Effect.callback<{ readonly count: number; readonly titles: readonly string[]; readonly height: number }>((resume) => {
        const settle = () =>
            document.querySelector('.telemetry-count')?.textContent.endsWith(`/${count}`) === true ? resume(Effect.sync(() => ({ count, titles: Array.fromIterable(document.querySelectorAll('.card-title')).map(({ textContent }) => textContent), height: element('.monolith').offsetHeight }))) : undefined;
        const observer = new MutationObserver(settle);
        observer.observe(document.body, { subtree: true, childList: true, characterData: true });
        settle();
        return Effect.sync(() => observer.disconnect());
    }).pipe(Effect.runPromise);

// --- [FIXTURES] ------------------------------------------------------------------------

const tabsOf = (count: number) =>
    Array.makeBy(count, (index) => {
        const url = index % 10 === 0 ? `https://system.rasm.dev/tokens/${index}` : `https://catalog-${index % 19}.example.org/item/${index}`;
        return Rank.Tab.make({
            id: index + 1,
            index,
            windowId: 1,
            title: index % 10 === 0 ? `Design Tokens ${index}` : `Catalog Entry ${index}`,
            url,
            ...Rank.parseUrl(url),
            pinned: false,
            audible: index % 50 === 0,
            muted: false,
            asleep: index % 3 === 0,
            active: index === 0,
            groupId: Rank.TAB_GROUP_ID_NONE,
            groupTitle: '',
            splitViewId: Rank.SPLIT_VIEW_ID_NONE,
            lastAccessed: EPOCH - index * 1000,
        });
    });

const openSwitcher = async () => {
    const listeners = new Set<(message: unknown) => void>();
    const silent = { addListener: Function.constVoid, removeListener: Function.constVoid };
    vi.stubGlobal('browser', {
        extension: { inIncognitoContext: false },
        i18n: { getMessage: (key: string) => (key === '@@bidi_dir' ? 'ltr' : key), getUILanguage: () => 'en' },
        runtime: {
            getURL: () => 'data:image/gif;base64,R0lGODlhAQABAAAAACwAAAAAAQABAAA=',
            connect: ({ name }: { readonly name: string }) => ({
                name,
                onMessage: { addListener: (listener: (message: unknown) => void) => listeners.add(listener), removeListener: (listener: (message: unknown) => void) => listeners.delete(listener) },
                onDisconnect: silent,
                postMessage: Function.constVoid,
                disconnect: Function.constVoid,
            }),
        },
    });
    Switcher.run({ mode: 'overlay', key: 'bench' });
    await vi.waitUntil(() => listeners.size > 0);
    return (message: { readonly _tag: string } & Record<string, unknown>) => listeners.forEach((listener) => listener(message));
};

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/varaq', () => {
    it('opening the switcher and typing into it', async ({ bench }) => {
        const post = await openSwitcher();
        const show = (tabs: readonly (typeof Rank.Tab.Type)[]) => {
            post({ _tag: 'Init', hostTabId: 1, hostWindowId: 1, by: 1, phase: 'Latched', css: '', tabs, closed: [] });
            return drawn(tabs.length);
        };
        await Workload.measure(
            bench,
            [100, 1000].map((count) => [count, { count, tabs: tabsOf(count) }] as const),
            (workload) => [
                workload('switcher.open tabs', {
                    beforeEach: () => show([]).then(Function.constVoid),
                    work: ({ tabs }) => show(tabs),
                    verify: ({ titles, height }) => {
                        assert.include(titles, 'Catalog Entry 1');
                        assert.isAbove(height, 0);
                    },
                    digest: ({ count, titles }) => [count, titles],
                }),
                workload('switcher.type tabs', {
                    beforeEach: ({ tabs }) => show(tabs).then(Function.constVoid),
                    work: ({ count }) => {
                        const input = element<HTMLInputElement>('.query-input');
                        input.value = QUERY;
                        input.dispatchEvent(new InputEvent('input', { bubbles: true, data: QUERY }));
                        return drawn(count / 10);
                    },
                    verify: ({ titles }) => assert.isTrue(Array.isReadonlyArrayNonEmpty(titles) && titles.every((title) => title.startsWith('Design Tokens'))),
                    digest: ({ count, titles }) => [count, titles],
                }),
            ],
        );
    });
});
