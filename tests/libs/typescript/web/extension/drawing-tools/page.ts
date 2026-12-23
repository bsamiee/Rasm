import { ContentUi } from '@rasm/web-extension/content-ui';
import { Scripting } from '@rasm/web-extension/scripting';
import { Storage } from '@rasm/web-extension/storage';
import { Effect, Fiber, Option, Schema, Stream } from 'effect';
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

const modules = { Effect, Fiber, KeyValueStore, Message, Option, Schema, Scripting, Storage, Stream, findTab, injectOverlay: async (url: string) => Effect.runPromise(Scripting.inject({ tabId: await findTab(url) }, { kind: 'script', file: path })) };
Object.assign(globalThis, { modules: { ...modules, ContentUi } });
