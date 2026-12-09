import { Array, DateTime, Option, Order, Predicate, SemVer } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const selectNewest = <A extends { readonly version: SemVer.SemVer; readonly published?: DateTime.Utc | undefined }>(current: SemVer.SemVer, releases: readonly A[]): Option.Option<A> => {
    const since = Option.flatMapNullishOr(
        Array.findFirst(releases, ({ version }) => SemVer.equals(version, current)),
        ({ published }) => published,
    );
    const counted = releases.filter(
        ({ version, published }) => SemVer.isGreaterThan(version, current) && (!SemVer.isPrerelease(version) || (!version.prerelease.some((id) => Predicate.isString(id) && COMMIT.test(id)) && !Option.exists(Option.all([since, Option.fromUndefinedOr(published)]), ([at, held]) => DateTime.isLessThan(held, at)))),
    );
    return Option.map(Option.liftPredicate(counted, Array.isReadonlyArrayNonEmpty<A>), Array.max(Order.mapInput(SemVer.Order, ({ version }: A) => version)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { selectNewest };
