import { once } from 'node:events';
import { createServer, type RequestListener } from 'node:http';
import { Schema } from 'effect';
import { onTestFinished } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const Listening = Schema.Struct({ port: Schema.Int });

// --- [OPERATIONS] ----------------------------------------------------------------------

const listen = (port = 0, listener?: RequestListener) => {
    const server = createServer(listener).listen(port, '127.0.0.1');
    const close = () => {
        const closed = server.listening ? server[Symbol.asyncDispose]() : Promise.resolve();
        server.closeAllConnections();
        return closed;
    };
    onTestFinished(close);
    return once(server, 'listening')
        .then(() => Schema.decodeUnknownPromise(Listening)(server.address()))
        .then((bound) => ({ ...bound, close }));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { listen };
