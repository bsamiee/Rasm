import { ok } from 'node:assert/strict';
import { hash } from 'node:crypto';
import { serialize } from 'node:v8';
import { Option } from 'effect';

// --- [STATE] ---------------------------------------------------------------------------

const state = { value: Option.none<unknown>() };

// --- [COMPOSITION] ---------------------------------------------------------------------

const Sink = {
    consume: <A>(value: A): A => {
        state.value = Option.some(value);
        return value;
    },

    digest: (value: unknown): string => hash('sha256', serialize(value), 'hex'),

    clear: (): void => {
        state.value = Option.none();
    },

    capture: (): string => {
        const { value } = state;
        ok(Option.isSome(value), 'Benchmark work oracle failed for "output capture"');
        const digest = Sink.digest(value.value);
        Sink.clear();
        return digest;
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sink };
