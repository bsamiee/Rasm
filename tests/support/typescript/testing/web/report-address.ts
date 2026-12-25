import { subscribe, unsubscribe } from 'node:diagnostics_channel';
import { closeSync, writeFileSync } from 'node:fs';
import { Server } from 'node:net';

// --- [VALUES] --------------------------------------------------------------------------

const LISTENING = 'tracing:net.server.listen:asyncEnd';
const REPORT = 3;

// --- [OPERATIONS] ----------------------------------------------------------------------

const report = (message: unknown): void => {
    const address = typeof message === 'object' && message !== null && 'server' in message && message.server instanceof Server ? message.server.address() : null;
    [address]
        .filter((bound) => typeof bound === 'object' && bound !== null)
        .forEach(({ port }) => {
            unsubscribe(LISTENING, report);
            writeFileSync(REPORT, `${port}`);
            closeSync(REPORT);
        });
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

subscribe(LISTENING, report);
