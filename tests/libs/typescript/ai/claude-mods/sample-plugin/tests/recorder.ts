import { Array, MutableRef } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

class Recorder<A> {
    readonly #entries = MutableRef.make<readonly A[]>([]);

    add(entry: A): void {
        MutableRef.update(this.#entries, Array.append(entry));
    }

    get entries(): readonly A[] {
        return MutableRef.get(this.#entries);
    }

    take(): readonly A[] {
        return MutableRef.getAndSet(this.#entries, []);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recorder };
