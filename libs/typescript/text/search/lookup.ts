import { Array, Effect, Function, Option, Predicate } from 'effect';
import { SearchError } from '#/errors';
import { SearchMatcher } from '#/matcher';

// --- [OPERATIONS] ----------------------------------------------------------------------

const lookup = <A>(
    candidates: Iterable<A>,
    { subject, name, names, matcher = SearchMatcher.default }: { readonly subject: string; readonly name?: string | undefined; readonly names: (candidate: A) => Array.NonEmptyReadonlyArray<string>; readonly matcher?: SearchMatcher | undefined },
): Effect.Effect<A, SearchError> => {
    const all = Array.fromIterable(candidates).map((candidate) => ({ candidate, candidateNames: names(candidate) }));
    const tests = name === undefined ? [Function.constTrue] : [(candidateName: string) => candidateName === name, (candidateName: string) => matcher.equivalence(candidateName, name)];
    const matches = Array.findFirst(tests, (test) =>
        Option.liftPredicate(
            all.filter(({ candidateNames }) => candidateNames.some(test)),
            Array.isReadonlyArrayNonEmpty,
        ),
    ).pipe(Option.getOrElse(Array.empty<(typeof all)[number]>));
    const firstNames = (rows: typeof all) => rows.map(({ candidateNames }) => Array.headNonEmpty(candidateNames));
    return Predicate.isTupleOf(matches, 1)
        ? Effect.succeed(matches[0].candidate)
        : Effect.failSync(() => (matches.length === 0 ? SearchError.of({ _tag: 'Missing' }, subject, undefined, { query: name, candidates: Array.dedupe(firstNames(all)) }) : SearchError.of({ _tag: 'Ambiguous' }, subject, undefined, { query: name, candidates: firstNames(matches) })));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { lookup };
