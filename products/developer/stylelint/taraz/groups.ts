import type { Array } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const groups = <A>(items: Array.NonEmptyReadonlyArray<A> | readonly A[], ...[key, ...inner]: readonly ((item: A) => unknown)[]): readonly Array.NonEmptyReadonlyArray<A>[] =>
    key === undefined ? [items].filter((group): group is Array.NonEmptyReadonlyArray<A> => group.length > 0) : [...Map.groupBy(items, key).values()].flatMap((group) => groups(group, ...inner));

// --- [EXPORTS] -------------------------------------------------------------------------

export { groups };
