import { Array, MutableRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Recorder<A> {
    readonly #entries = MutableRef.make<readonly A[]>([]);

    get entries(): readonly A[] {
        return MutableRef.get(this.#entries);
    }

    add(entry: A): void {
        MutableRef.update(this.#entries, Array.append(entry));
    }

    take(): readonly A[] {
        return MutableRef.getAndSet(this.#entries, []);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recorder };
