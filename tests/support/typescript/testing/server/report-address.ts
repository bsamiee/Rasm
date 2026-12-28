import { tracingChannel } from 'node:diagnostics_channel';
import { closeSync, writeFileSync } from 'node:fs';
import { Server } from 'node:net';

// --- [VALUES] --------------------------------------------------------------------------

const listening = tracingChannel('net.server.listen').asyncEnd;

// --- [OPERATIONS] ----------------------------------------------------------------------

const report = (message: unknown): void => {
    const address = typeof message === 'object' && message !== null && 'server' in message && message.server instanceof Server ? message.server.address() : null;
    [address]
        .filter((bound) => typeof bound === 'object' && bound !== null)
        .forEach(({ port }) => {
            using files = new DisposableStack();
            listening.unsubscribe(report);
            writeFileSync(files.adopt(3, closeSync), `${port}`);
        });
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

listening.subscribe(report);
