import { AssertionError } from 'node:assert/strict';
import { hash } from 'node:crypto';
import { inspect } from 'node:util';
import { Option } from 'effect';

// --- [STATE] ---------------------------------------------------------------------------

const state = { value: Option.none<unknown>() };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Sink = {
    consume: (value: unknown): void => {
        state.value = Option.some(value);
    },

    clear: (): void => {
        state.value = Option.none();
    },

    capture: (): string => {
        const value = Option.getOrThrowWith(state.value, () => new AssertionError({ message: 'Benchmark work oracle failed for "output capture"' }));
        Sink.clear();
        return hash('sha256', inspect(value, { depth: Infinity, maxArrayLength: Infinity, maxStringLength: Infinity, customInspect: false }));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sink };
