import { ExtensionAction } from '@rasm/web-extension/action';
import { ExtensionKeyValueStore } from '@rasm/web-extension/key-value-store';
import { localize } from '@rasm/web-extension/localize';
import { openMenu } from '@rasm/web-extension/open-menu';
import { openMissingShortcuts } from '@rasm/web-extension/open-missing-shortcuts';
import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { ExtensionPort } from '@rasm/web-extension/port';
import { ExtensionStorage } from '@rasm/web-extension/storage';
import { Array, Effect, Logger, Option, Queue, Schema, Stream } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { Message } from '#/sample-extension/message';
import { path } from '#/sample-extension/overlay?script';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface Window {
        readonly modules: typeof modules & { readonly ExtensionOverlay: typeof ExtensionOverlay; readonly ExtensionStorage: typeof ExtensionStorage };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findTab = async (url: string) => {
    const [tab] = await browser.tabs.query({ url });
    return Option.getOrThrow(Option.fromNullishOr(tab?.id));
};

const drawShare = (options: Parameters<typeof ExtensionOverlay.open<'div'>>[0]) => {
    const overlay = Option.getOrThrow(ExtensionOverlay.open(options));
    overlay.popover.append(Object.assign(document.createElement('button'), { textContent: 'Share', onclick: () => Object.assign(document, { title: 'pressed' }) }));
    return overlay;
};

const showDialogs = (html: string, order: readonly string[]) => {
    document.body.setHTMLUnsafe(html);
    const roots = [document.body, ...Array.fromNullishOr(document.body.firstElementChild instanceof HTMLElement ? browser.dom.openOrClosedShadowRoot(document.body.firstElementChild) : null)];
    order.forEach((id) => {
        roots.forEach((root) => {
            root.querySelector<HTMLDialogElement>(`#${id}`)?.showModal();
        });
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const modules = {
    Array,
    Effect,
    ExtensionAction,
    ExtensionKeyValueStore,
    ExtensionPort,
    KeyValueStore,
    Logger,
    Message,
    Option,
    Queue,
    Schema,
    Stream,
    findTab,
    localize,
    openMenu,
    openMissingShortcuts,
    showDialogs,
    drawShare,
    injectOverlay: async (url: string) => browser.scripting.executeScript({ target: { tabId: await findTab(url) }, files: [path] }),
};
Object.assign(globalThis, { modules: { ...modules, ExtensionOverlay, ExtensionStorage } });
