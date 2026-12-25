import { Array, DateTime, Option, Order, Predicate, SemVer } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const COMMIT = /^g?[\da-f]{7,40}$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const newestRelease = <A extends { readonly version: SemVer.SemVer; readonly published?: DateTime.Utc | undefined }>(releases: readonly A[], current: SemVer.SemVer): Option.Option<A> => {
    const since = Array.findFirst(releases, ({ version }) => SemVer.equals(version, current)).pipe(Option.flatMapNullishOr(({ published }) => published));
    const isAbandoned = ({ published }: A) => Option.exists(Option.all([Option.fromUndefinedOr(published), since]), ([publishedAt, limit]) => DateTime.isLessThan(publishedAt, limit));
    const isSnapshot = ({ version }: A) => version.prerelease.some((id) => Predicate.isString(id) && COMMIT.test(id));
    const newer = releases.filter((release) => SemVer.isGreaterThan(release.version, current) && !(SemVer.isPrerelease(release.version) && (isSnapshot(release) || isAbandoned(release))));
    return Option.map(Option.liftPredicate(newer, Array.isReadonlyArrayNonEmpty<A>), Array.max(Order.mapInput(SemVer.Order, ({ version }: A) => version)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { newestRelease };
