import { getEventListeners } from 'node:events';
import { Effect, Number, Option } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class FakeEventTarget extends EventTarget {
    readonly #events: ReadonlyMap<string, PromiseWithResolvers<void>>;
    readonly ready = Effect.promise(async () => {
        await Promise.all(this.#events.values().map(({ promise }) => promise));
    });

    constructor(events: readonly string[]) {
        super();
        this.#events = new Map(events.map((event) => [event, Promise.withResolvers<void>()]));
    }

    subscribeToEvent(event: string) {
        return this.#events.has(event);
    }

    override addEventListener(...registration: Parameters<EventTarget['addEventListener']>) {
        const subscription = Option.getOrThrowWith(Option.fromNullishOr(this.#events.get(registration[0])), () => new Error(`${registration[0]} is not stated on this event target`));
        super.addEventListener(...registration);
        subscription.resolve();
    }

    listenerCount() {
        return Number.sumAll(this.#events.keys().map((event) => getEventListeners(this, event).length));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { FakeEventTarget };
