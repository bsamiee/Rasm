import { Array, Effect, flow } from 'effect';
import { SearchError } from '#/errors';
import { SearchMatcher } from '#/matcher';

// --- [OPERATIONS] ----------------------------------------------------------------------

const lookup = <A>(
    candidates: Iterable<A>,
    { subject, name, names, matcher = SearchMatcher.default }: { readonly subject: string; readonly name?: string | undefined; readonly names: (candidate: A) => Array.NonEmptyReadonlyArray<string>; readonly matcher?: SearchMatcher | undefined },
): Effect.Effect<A, SearchError> => {
    const all = Array.fromIterable(candidates);
    const holding = (same: (held: string, wanted: string) => boolean) =>
        name === undefined
            ? all
            : all.filter(
                  flow(
                      names,
                      Array.some((held) => same(held, name)),
                  ),
              );
    const exact = holding(Object.is);
    const primary = flow(names, Array.headNonEmpty);
    return Array.match(Array.isReadonlyArrayNonEmpty(exact) ? exact : holding(matcher.equivalence), {
        onEmpty: () => Effect.failSync(() => SearchError.of({ _tag: 'Missing' }, subject, undefined, { query: name, candidates: Array.dedupe(all.map(primary)) })),
        onNonEmpty: (found) => (found.length === 1 ? Effect.succeed(Array.headNonEmpty(found)) : Effect.failSync(() => SearchError.of({ _tag: 'Ambiguous' }, subject, undefined, { query: name, candidates: found.map(primary) }))),
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { lookup };
