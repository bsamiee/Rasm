import type { EventEmitter } from 'node:events';
import type { Stream } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const eventTarget = (emitter: Pick<EventEmitter, 'on' | 'off'>): Stream.EventListener => ({
    addEventListener: (event, report) => {
        emitter.on(event, report);
    },
    removeEventListener: (event, report) => {
        emitter.off(event, report);
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { eventTarget };
