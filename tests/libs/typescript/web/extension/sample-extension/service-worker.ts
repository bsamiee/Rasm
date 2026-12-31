import { ExtensionOverlay } from '@rasm/web-extension/overlay';
import { Schema } from 'effect';
import { Message } from '#/sample-extension/message';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDone = Schema.is(Message.cases.Done);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

ExtensionOverlay.forwardPageZoom();

browser.runtime.onConnect.addListener((port) => {
    port.onMessage.addListener((message: unknown) => {
        port.postMessage(message);
        if (isDone(message)) {
            port.disconnect();
        }
    });
});
