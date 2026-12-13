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

    capture: (format: (value: unknown) => string): string => {
        const value = Option.getOrThrowWith(state.value, () => new Error('The benchmark oracle captured no output'));
        Sink.clear();
        return format(value);
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sink };
