import { Scripting } from '@rasm/web-extension/scripting';
import { Effect, Schema } from 'effect';
import { Message } from '#/drawing-tools/message';

// --- [MODELS] --------------------------------------------------------------------------

const isDone = Schema.is(Message.cases.Done);

// --- [COMPOSITION] ---------------------------------------------------------------------

Scripting.forwardZoom().pipe(Effect.andThen(Effect.never), Effect.scoped, Effect.runFork);
browser.runtime.onConnect.addListener((port) => {
    port.onMessage.addListener((message: unknown) => {
        port.postMessage(message);
        if (isDone(message)) {
            port.disconnect();
        }
    });
});
