import { Option } from 'effect';
import type { Bench } from 'vitest';
import { Oracle } from '#/bench/oracle';
import { Sink } from '#/bench/sink';

// --- [TYPES] ---------------------------------------------------------------------------

interface Work<A, B> {
    readonly work: () => B;
    readonly validate: (value: A) => boolean;
    readonly fingerprint: (value: A) => unknown;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const observation = <A>(name: string, { validate, fingerprint }: Omit<Work<A, unknown>, 'work'>) => {
    const state = { value: Option.none<A>() };
    return {
        observe: (value: A) => {
            state.value = Option.some(value);
            return value;
        },
        validate: () => {
            const value = Option.getOrThrow(state.value);
            state.value = Option.none();
            Oracle.verify(name, validate(value));
            Sink.consume(fingerprint(value));
        },
    };
};

const BenchmarkCase = {
    sync: <A, const N extends string>(bench: Bench, name: N, input: Work<A, A>) => {
        const observed = observation(name, input);
        return bench(name, { afterAll: observed.validate }, () => observed.observe(input.work()));
    },
    async: <A, const N extends string>(bench: Bench, name: N, input: Work<A, Promise<A>>) => {
        const observed = observation(name, input);
        return bench(name, { afterAll: observed.validate }, async () => observed.observe(await input.work()));
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchmarkCase };
