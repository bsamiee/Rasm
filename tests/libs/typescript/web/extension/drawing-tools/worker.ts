import { forwardPageZoom } from '@rasm/web-extension/forward-page-zoom';
import { Effect, Schema } from 'effect';
import { Message } from '#/drawing-tools/message';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDone = Schema.is(Message.cases.Done);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

forwardPageZoom.pipe(Effect.andThen(Effect.never), Effect.scoped, Effect.runFork);
browser.runtime.onConnect.addListener((port) => {
    port.onMessage.addListener((message: unknown) => {
        port.postMessage(message);
        if (isDone(message)) {
            port.disconnect();
        }
    });
});
