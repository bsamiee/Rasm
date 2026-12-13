import { identity } from 'effect';
import type { Bench, BenchFnOptions } from 'vitest';
import { Sink } from '#/bench/sink';

// --- [TYPES] ---------------------------------------------------------------------------

interface Work<A, B> {
    readonly work: () => B;
    readonly validate: (value: A) => void;
    readonly fingerprint?: (value: A) => unknown;
    readonly options?: Omit<BenchFnOptions, 'afterAll'>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const EMPTY: unique symbol = Symbol('empty');

// --- [OPERATIONS] ----------------------------------------------------------------------

const observation = <A>({ validate, fingerprint = identity, options }: Omit<Work<A, unknown>, 'work'>) => {
    const slot: { value: A | typeof EMPTY } = { value: EMPTY };
    return {
        observe: (value: A): A => {
            slot.value = value;
            return value;
        },
        options: {
            ...options,
            afterAll: (): void => {
                const { value } = slot;
                slot.value = EMPTY;
                Sink.clear();
                if (value !== EMPTY) {
                    validate(value);
                    Sink.consume(fingerprint(value));
                }
            },
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const BenchmarkCase = {
    sync: <A, const N extends string>(bench: Bench, name: N, input: Work<A, A>) => {
        const observed = observation(input);
        return bench(name, observed.options, () => observed.observe(input.work()));
    },
    async: <A, const N extends string>(bench: Bench, name: N, input: Work<A, Promise<A>>) => {
        const observed = observation(input);
        return bench(name, observed.options, () => input.work().then(observed.observe));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchmarkCase };
