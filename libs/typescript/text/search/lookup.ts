import { Array, Effect, Function, Option, Predicate } from 'effect';
import { SearchError } from '#/errors';
import { SearchMatcher } from '#/matcher';

// --- [OPERATIONS] ----------------------------------------------------------------------

const lookup = <A>(
    candidates: Iterable<A>,
    { subject, name, names, matcher = SearchMatcher.default }: { readonly subject: string; readonly name?: string | undefined; readonly names: (candidate: A) => Array.NonEmptyReadonlyArray<string>; readonly matcher?: SearchMatcher | undefined },
): Effect.Effect<A, SearchError> => {
    const all = Array.fromIterable(candidates).map((candidate) => ({ candidate, held: names(candidate) }));
    const tests = name === undefined ? [Function.constTrue] : [(held: string) => held === name, (held: string) => matcher.equivalence(held, name)];
    const found = Array.findFirst(tests, (test) =>
        Option.liftPredicate(
            all.filter(({ held }) => held.some(test)),
            Array.isReadonlyArrayNonEmpty,
        ),
    ).pipe(Option.getOrElse(Array.empty<(typeof all)[number]>));
    const primary = (rows: typeof all) => rows.map(({ held }) => Array.headNonEmpty(held));
    return Predicate.isTupleOf(found, 1)
        ? Effect.succeed(found[0].candidate)
        : Effect.failSync(() => (found.length === 0 ? SearchError.of({ _tag: 'Missing' }, subject, undefined, { query: name, candidates: Array.dedupe(primary(all)) }) : SearchError.of({ _tag: 'Ambiguous' }, subject, undefined, { query: name, candidates: primary(found) })));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { lookup };
