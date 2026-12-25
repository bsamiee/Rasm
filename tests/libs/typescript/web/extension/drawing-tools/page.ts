import { ContentUi } from '@rasm/web-extension/content-ui';
import { layerKeyValueStore } from '@rasm/web-extension/layer-key-value-store';
import { localize } from '@rasm/web-extension/localize';
import { openPort } from '@rasm/web-extension/open-port';
import { openStorage } from '@rasm/web-extension/open-storage';
import { Effect, Logger, Option, Queue, Schema, Stream } from 'effect';
import { KeyValueStore } from 'effect/persistence';
import { Message } from '#/drawing-tools/message';
import { path } from '#/drawing-tools/overlay?script';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface Window {
        readonly modules: typeof modules & { readonly ContentUi: typeof ContentUi };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findTab = async (url: string) => {
    const [tab] = await browser.tabs.query({ url });
    return Option.getOrThrow(Option.fromNullishOr(tab?.id));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const modules = { Effect, KeyValueStore, Logger, Message, Option, Queue, Schema, Stream, findTab, layerKeyValueStore, localize, openPort, openStorage, injectOverlay: async (url: string) => browser.scripting.executeScript({ target: { tabId: await findTab(url) }, files: [path] }) };
Object.assign(globalThis, { modules: { ...modules, ContentUi } });
