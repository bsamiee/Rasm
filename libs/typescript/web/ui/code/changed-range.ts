import { Iterable } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const changedRange = <A extends string | readonly unknown[]>(before: A, after: A) => {
    const shared = Math.min(before.length, after.length);
    const count = (limit: number, matches: (index: number) => boolean) =>
        Iterator.from(Iterable.range(0))
            .take(limit)
            .find((index) => !matches(index)) ?? limit;
    const prefixLength = before === after ? shared : count(shared, (index) => before[index] === after[index]);
    const suffixLength = count(shared - prefixLength, (index) => before.at(-1 - index) === after.at(-1 - index));
    return { prefixLength, suffixLength };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { changedRange };
