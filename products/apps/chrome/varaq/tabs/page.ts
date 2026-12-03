import { Effect } from 'effect';
import { mount, reveal, unmount, watch, zoom } from '#/content-script?injection';
import { SwitchError } from '#/error';

// --- [OPERATIONS] ----------------------------------------------------------------------

const inject = <A extends unknown[], R>(target: chrome.scripting.InjectionTarget, func: (...args: A) => R, ...args: A) =>
    Effect.tryPromise({ try: () => browser.scripting.executeScript({ target, func, args, injectImmediately: true }), catch: SwitchError.of({ _tag: 'Unhosted' }, `tab ${target.tabId}`) });

const Page = {
    open: Effect.fnUntraced(function* (tabId: number, key: string, held: boolean) {
        if (held) {
            yield* inject({ tabId, allFrames: true }, watch, key).pipe(Effect.ignore, Effect.forkChild({ startImmediately: true }));
        }
        const factor = yield* Effect.tryPromise({ try: () => browser.tabs.getZoom(tabId), catch: SwitchError.of({ _tag: 'Gone' }, `tab ${tabId}`) });
        yield* inject({ tabId }, mount, key, factor);
    }),
    reveal: (tabId: number, key: string, seed: string, width: number) => Effect.map(inject({ tabId }, reveal, key, seed, width), (injected) => injected.some(({ result }) => result === true)),
    zoom: (tabId: number, key: string, factor: number) => Effect.asVoid(inject({ tabId }, zoom, key, factor)),
    close: (tabId: number, key: string, kept: boolean) => Effect.asVoid(inject({ tabId, allFrames: true }, unmount, key, kept)),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Page };
