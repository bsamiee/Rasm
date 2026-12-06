import { Array, DateTime, Option, Order, Predicate, SemVer } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const newest = <A extends { readonly version: SemVer.SemVer; readonly published?: DateTime.Utc | undefined }>(current: SemVer.SemVer, releases: readonly A[]): Option.Option<A> => {
    const since = Option.flatMapNullishOr(
        Array.findFirst(releases, ({ version }) => SemVer.equals(version, current)),
        ({ published }) => published,
    );
    const dated = (published: DateTime.Utc | undefined) => Option.match(Option.all([since, Option.fromUndefinedOr(published)]), { onNone: () => true, onSome: ([at, held]) => DateTime.isGreaterThanOrEqualTo(held, at) });
    const counted = releases.filter(({ version, published }) => SemVer.isGreaterThan(version, current) && (!SemVer.isPrerelease(version) || (!version.prerelease.some((id) => Predicate.isString(id) && COMMIT.test(id)) && dated(published))));
    return Option.map(Option.liftPredicate(counted, Array.isReadonlyArrayNonEmpty<A>), Array.max(Order.mapInput(SemVer.Order, ({ version }: A) => version)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { newest };
