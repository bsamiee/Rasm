import { isAbsolute, parse } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Cause, Context, Effect, Equivalence, Function, HashMap, HashSet, Layer, Option, Predicate, Record, Ref, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SubscriptionRef } from 'effect';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { AutomationClient } from '#/client';

// --- [TYPES] ---------------------------------------------------------------------------

const Location: Schema.Codec<URL, string> = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(URL), {
        decode: SchemaGetter.transformEffect((text: string, options) => {
            const parsed = URL.parse(text) ?? (isAbsolute(text) ? pathToFileURL(text) : undefined);
            return parsed === undefined ? Effect.fail(new SchemaIssue.InvalidValue({ message: `${text}: expected URL or absolute path` }, text, options)) : Effect.succeed(parsed);
        }),
        encode: SchemaGetter.transform((url: URL) => url.href),
    }),
);

const Application = Schema.Struct({ ...Installation.fields, product: Schema.String, channel: Schema.OptionFromOptionalKey(Schema.Literals(['release', 'beta'])), drivenBy: Installation.fields.claim });
type Identified = Omit<typeof Application.Type, 'drivenBy'>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLocation = Schema.decodeOption(Location);
const decodeInstance = Schema.decodeOption(Instance.fields.instance);
const isBackground = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const hrefOf = (application: Pick<Installation, 'url'>) => application.url.href;
const stemOf = ({ url }: Pick<Installation, 'url'>) => parse(fileURLToPath(url)).name;
const rankByName = SearchMatcher.default.rank({ fields: { name: { value: ({ name }: Pick<Installation, 'name'>) => name, initials: false, typos: false } } });
const rankInstances = SearchMatcher.default.rank({ fields: { name: { value: (each: Pick<Instance, 'url' | 'identifier' | 'name'>) => [each.identifier, ...Array.fromNullishOr(each.name), stemOf(each)], initials: false, typos: false } } });
const sameBundle = Equivalence.mapInput(Equivalence.String, hrefOf);
const sameProduct = Equivalence.mapInput(Equivalence.String, ({ product }: typeof Application.Type) => product);
const claimant = (installations: readonly Pick<Installation, 'claim'>[]) => {
    const claims = Array.getSomes(installations.map(Struct.get('claim')));
    return (identifier: Installation['identifier']) => Array.findFirst(claims, ({ prefixes }) => prefixes.some((prefix) => identifier.startsWith(prefix)));
};
const withClaims = (applications: readonly Identified[], claimants: readonly Pick<Installation, 'claim'>[]) => {
    const claimedBy = claimant(claimants);
    return applications.map((application) => ({ ...application, drivenBy: claimedBy(application.identifier) }));
};
const toListing = (source: typeof Installation.Listing.Type, listed: readonly Identified[], unlisted: readonly Identified[]) => {
    const entries = withClaims(Array.unionWith(listed, unlisted, sameBundle), [...source.installations, ...unlisted]);
    return { source, listed, unlisted, entries, byBundle: Record.fromIterableBy(entries, hrefOf) };
};
const lookup = Effect.fnUntraced(function* <E, R>({
    applications,
    query,
    searchMore,
    prefer = HashSet.empty(),
}: {
    readonly applications: readonly (typeof Application.Type)[];
    readonly query: string;
    readonly searchMore: Effect.Effect<{ readonly applications: readonly (typeof Application.Type)[]; readonly failure: Error | undefined }, E, R>;
    readonly prefer?: HashSet.HashSet<string> | undefined;
}) {
    const matchesAny = Array.containsWith(SearchMatcher.default.equivalence);
    const isExactName = Function.memoize((application: typeof Application.Type) => matchesAny([application.name, stemOf(application), application.identifier, application.url.href], query));
    const isNamed = (application: typeof Application.Type) => isExactName(application) || matchesAny([application.product, ...Option.toArray(application.bundleName)], query);
    const isPreferred = (application: typeof Application.Type) => HashSet.has(prefer, application.url.href) && isExactName(application);
    const isEnough = applications.some(isPreferred) || (applications.some(isNamed) && HashSet.isSubset(prefer, HashSet.fromIterable(applications.map(hrefOf))));
    const more = isEnough ? undefined : yield* searchMore;
    const all = more === undefined ? applications : [...applications, ...more.applications];
    const matches = (entries: typeof applications) => [() => Array.dedupeWith(entries.filter(isExactName), sameProduct), () => entries.filter(isNamed)];
    const pools = [() => Array.dedupeWith(all.filter(isPreferred), sameBundle), ...matches(applications), ...(more === undefined ? [] : matches(all))];
    const matched = Option.getOrElse(
        Array.findFirst(pools, (pool) => Option.liftPredicate(pool(), Array.isReadonlyArrayNonEmpty)),
        () => {
            const ranked = new Set(rankByName(all, query).map(Struct.get('item')));
            return all.filter((application) => ranked.has(application));
        },
    );
    const first = Array.groupBy(all, Struct.get('product'));
    const results = matched.some(isExactName)
        ? matched
        : Array.dedupeWith(
              matched.map((application) => first[application.product]?.[0] ?? application),
              sameProduct,
          );
    return yield* Predicate.isTupleOf(results, 1)
        ? Effect.succeed(results[0])
        : Array.match(results, {
              onEmpty: () => (more?.failure === undefined ? SearchError.from({ _tag: 'Missing' }, 'application installed or running', { query, candidates: Array.dedupe(all.map(Struct.get('name'))) })() : Effect.fail(more.failure)),
              onNonEmpty: (several) => {
                  const names = Array.groupBy(several, Struct.get('name'));
                  return SearchError.from({ _tag: 'Ambiguous' }, 'application', { query, candidates: several.map(({ name, url }) => (names[name]?.length === 1 ? name : `${name} (${url.href})`)) })();
              },
          });
});
const make = Effect.fnUntraced(function* <E extends Error = never, R = never>({
    identify = (offered) => Effect.succeed(offered.map((installation) => ({ ...installation, product: installation.identifier, channel: Option.none() }))),
}: { readonly identify?: ((offered: readonly Installation[]) => Effect.Effect<readonly Identified[], E, R>) | undefined } = {}) {
    const [client, services, scope, state, urlsByInstance] = yield* Effect.all([AutomationClient, Effect.context<R>(), Effect.scope, SubscriptionRef.make<ReturnType<typeof toListing> | undefined>(undefined), Ref.make(HashMap.empty<Instance['instance'], URL>())]);
    const list = (found: readonly Installation[]) => Effect.provideContext(identify(found.filter(Predicate.not(isBackground))), services);
    const refresh = SubscriptionRef.modifySomeEffect(state, (previous) =>
        Effect.flatMap(client.installed.get, (source) =>
            previous?.source === source
                ? Effect.succeed([previous, Option.none()] as const)
                : list(source.installations).pipe(
                      Effect.catch((error) => (previous === undefined ? Effect.fail(error) : Effect.as(Effect.logError('application listing failed, last listing stands', Cause.fail(error)), previous.listed))),
                      Effect.map((listed) => {
                          const next = toListing(source, listed, previous?.unlisted ?? []);
                          return [next, Option.some(next)] as const;
                      }),
                  ),
        ),
    );
    const observe = yield* client.installed.changes.pipe(
        Stream.runForEach(() => refresh.pipe(Effect.ignore({ log: 'Error', message: 'application listing failed' }))),
        Effect.forkIn(scope, { startImmediately: true }),
        Effect.provideContext(services),
        Effect.cached,
    );
    const snapshot = Effect.tap(refresh, () => observe);
    yield* client.installed.changes.pipe(
        Stream.map(Struct.get('unreadable')),
        Stream.flattenIterable,
        Stream.mapAccum(HashSet.empty<Pick<(typeof Installation.Listing.Type)['unreadable'][number], 'reason' | 'values' | 'message'>>, (logged, failure) => {
            const { reason, values, message } = failure;
            const key = { reason, values, message };
            return HashSet.has(logged, key) ? [logged, []] : [HashSet.add(logged, key), [failure]];
        }),
        Stream.runForEach((failure) => Effect.logWarning('application bundle left out of listing', Cause.fail(failure))),
        Effect.forkScoped,
    );
    yield* client.instances.changes.pipe(
        Stream.runForEach((instances) => Ref.update(urlsByInstance, HashMap.setMany(instances.entries.map(({ instance, url }): readonly [Instance['instance'], URL] => [instance, url])))),
        Effect.forkScoped({ startImmediately: true }),
    );
    const identifyInstallations = (offered: readonly Installation[]) => Effect.flatMap(client.installed.get, ({ installations }) => Effect.map(list(offered), (applications) => withClaims(applications, [...installations, ...offered])));
    const find = Effect.fnUntraced(function* (query: string, prefer?: HashSet.HashSet<string>) {
        const current = yield* snapshot;
        const { entries, byBundle } = current;
        const remember = (application: typeof Application.Type) =>
            SubscriptionRef.modifySome(state, (latest = current) => {
                const known = latest.byBundle[application.url.href];
                return known === undefined ? [application, Option.some(toListing(latest.source, latest.listed, [...latest.unlisted, application]))] : [known, Option.none()];
            });
        const instanceURL = (instance: Instance['instance']) =>
            Effect.flatMap(Ref.get(urlsByInstance), (urls) =>
                HashMap.get(urls, instance).pipe(
                    Option.match({
                        onSome: Effect.succeed,
                        onNone: () =>
                            client.instances.get.pipe(
                                Effect.map((instances) => Option.map(instances.get(instance), Struct.get('url'))),
                                Effect.flatMap(Effect.fromOption(SearchError.from({ _tag: 'Missing' }, 'application instance', { query }))),
                            ),
                    }),
                ),
            );
        const location = yield* Option.match(decodeInstance(query), { onNone: () => Effect.succeed(decodeLocation(query)), onSome: (instance) => Effect.asSome(instanceURL(instance)) });
        const bundle = location.pipe(
            Option.filter(({ protocol }) => protocol === 'file:'),
            Option.map((url) => (url.pathname.endsWith('/') ? url : new URL(`${url.pathname}/`, url))),
        );
        const search = Effect.gen(function* () {
            const [{ installations, unreadable }, live] = yield* Effect.all([client.installations({ name: query }), Effect.result(client.instances.get)], { concurrency: 'unbounded' });
            const known = new Set([...Struct.keys(byBundle), ...installations.map(hrefOf)]);
            const candidates = Result.match(live, { onFailure: () => [], onSuccess: ({ running }) => running.filter(({ url }) => !known.has(url.href)) });
            const ranked = rankInstances(Array.dedupeWith(candidates, sameBundle), query);
            const active = yield* Effect.forEach(
                ranked,
                ({ item: { url } }) =>
                    client.installation({ url }).pipe(
                        Effect.tapError((error) => Effect.logWarning(Cause.fail(error))),
                        Effect.result,
                    ),
                { concurrency: 'unbounded' },
            );
            const offered = Array.dedupeWith([...installations, ...Array.getSuccesses(active)], sameBundle).filter(({ url }) => !Record.has(byBundle, url.href));
            const found = yield* Array.isReadonlyArrayEmpty(offered) ? Effect.succeed([]) : identifyInstallations(offered);
            return { applications: found, failure: Array.getFailures([live, ...active])[0] ?? unreadable[0] };
        });
        const locate = Effect.fnUntraced(function* (url: URL) {
            const installation = yield* client.installation({ url }).pipe(Effect.filterOrFail(Predicate.not(isBackground), (entry) => new Cause.IllegalArgumentError(`${entry.name}: activation policy ${entry.activationPolicy}, no window to drive`)));
            const offered = yield* identifyInstallations([installation]);
            return yield* Effect.fromOption(Option.firstSomeOf([Record.get(byBundle, installation.url.href), Array.head(offered)]), SearchError.from({ _tag: 'Missing' }, 'listed application', { query }));
        });
        return yield* Option.match(bundle, { onNone: () => lookup({ applications: entries, query, searchMore: search, prefer }), onSome: (url) => Option.match(Record.get(byBundle, url.href), { onSome: Effect.succeed, onNone: () => locate(url) }) }).pipe(Effect.flatMap(remember));
    });
    return {
        entries: Effect.map(snapshot, Struct.get('entries')),
        byBundle: Effect.map(snapshot, Struct.get('byBundle')),
        changes: Stream.unwrap(Effect.as(observe, SubscriptionRef.changes(state))).pipe(Stream.filter(Predicate.isNotUndefined), Stream.map(Struct.get('entries')), Stream.interruptWhen(Effect.ignore(client.ended))),
        identifyInstallations,
        find,
        findUnclaimed: Effect.fnUntraced(function* (query: string, prefer?: HashSet.HashSet<string>) {
            const application = yield* find(query, prefer);
            return yield* Option.match(application.drivenBy, { onNone: () => Effect.succeed(application), onSome: (owner) => Effect.fail(new Cause.IllegalArgumentError(`${application.name}: driven by MCP server ${owner.server} (${owner.scope})`)) });
        }),
        drivenBy: (identifier: string) => Effect.map(client.installed.get, ({ installations }) => claimant(installations)(identifier)),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class ApplicationCatalog extends Context.Service<ApplicationCatalog>()('@rasm/macos-automation/application/catalog.node/ApplicationCatalog', { make }) {
    static readonly layer = <E extends Error = never, R = never>(...args: Parameters<typeof make<E, R>>) => Layer.effect(ApplicationCatalog, make(...args));
    static readonly Location = Location;
    static readonly Application = Application;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationCatalog };
