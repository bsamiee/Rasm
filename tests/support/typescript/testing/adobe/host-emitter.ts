import { getEventListeners } from 'node:events';
import { Deferred, Effect, Function, Number } from 'effect';

// --- [SERVICES] ------------------------------------------------------------------------

class HostEmitter extends EventTarget {
    readonly subscribeToEvent: (event: string) => boolean;
    readonly #events: readonly string[];
    readonly #heard = Deferred.makeUnsafe<void>();
    readonly ready = Deferred.await(this.#heard);

    constructor(events: readonly string[], accepts: (event: string) => boolean = Function.constTrue) {
        super();
        this.#events = events;
        this.subscribeToEvent = accepts;
    }

    override addEventListener(...registration: Parameters<EventTarget['addEventListener']>) {
        super.addEventListener(...registration);
        if (this.#events.every((event) => getEventListeners(this, event).length > 0)) {
            Deferred.doneUnsafe(this.#heard, Effect.void);
        }
    }

    listenerCount() {
        return Number.sumAll(this.#events.map((event) => getEventListeners(this, event).length));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { HostEmitter };
