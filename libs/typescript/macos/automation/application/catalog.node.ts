import { isAbsolute, parse } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Cause, Context, Effect, Equivalence, HashMap, HashSet, Layer, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SubscriptionRef } from 'effect';
import { Installation } from '#/application/installation';
import type { Instance } from '#/application/instance';
import { AutomationClient } from '#/client';

// --- [TYPES] ---------------------------------------------------------------------------

const Location: Schema.Codec<URL, string> = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(URL), {
        decode: SchemaGetter.transformEffect((given: string, options) => {
            const parsed = URL.parse(given) ?? (isAbsolute(given) ? pathToFileURL(given) : undefined);
            return parsed === undefined ? Effect.fail(new SchemaIssue.InvalidValue({ message: `${given}: expected URL or absolute path` }, given, options)) : Effect.succeed(parsed);
        }),
        encode: SchemaGetter.transform((url: URL) => url.href),
    }),
);

const Application = Schema.Struct({ ...Installation.fields, product: Schema.String, channel: Schema.OptionFromOptionalKey(Schema.Literals(['release', 'beta'])), drivenBy: Installation.fields.claim });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLocation = Schema.decodeOption(Location);
const isBackground = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const hrefOf = (row: Pick<Installation, 'url'>) => row.url.href;
const stemOf = ({ url }: Pick<Installation, 'url'>) => parse(fileURLToPath(url)).name;
const rankByName = SearchMatcher.default.rank({ fields: { name: { value: ({ name }: Pick<Installation, 'name'>) => name, initials: false } } });
const rankInstances = SearchMatcher.default.rank({ fields: { name: { value: (each: Pick<Instance, 'url' | 'identifier' | 'name'>) => [each.identifier, ...Array.fromNullishOr(each.name), stemOf(each)], initials: false } } });
const sameBundle = Equivalence.mapInput(Equivalence.String, hrefOf);
const sameProduct = Equivalence.mapInput(Equivalence.String, ({ product }: typeof Application.Type) => product);
const snapshot = (listed: readonly (typeof Application.Type)[], kept: readonly (typeof Application.Type)[]) => {
    const entries = Array.unionWith(listed, kept, sameBundle);
    return { listed, kept, entries, byBundle: Record.fromIterableBy(entries, hrefOf) };
};
const claimant = (installations: readonly Pick<Installation, 'claim'>[]) => {
    const claims = Array.getSomes(installations.map(Struct.get('claim')));
    return (identifier: Installation['identifier']) => Array.findFirst(claims, ({ prefixes }) => prefixes.some((prefix) => identifier.startsWith(prefix)));
};
const lookup = Effect.fnUntraced(function* <E, R>({ rows, query, further, prefer = HashSet.empty() }: { readonly rows: readonly (typeof Application.Type)[]; readonly query: string; readonly further: Effect.Effect<readonly (typeof Application.Type)[], E, R>; readonly prefer?: HashSet.HashSet<string> | undefined }) {
    const states = Array.containsWith(SearchMatcher.default.equivalence);
    const isForm = (row: typeof Application.Type) => states([row.name, stemOf(row), row.identifier, row.url.href], query);
    const isNamed = (row: typeof Application.Type) => isForm(row) || states([row.product, ...Option.toArray(row.bundleName)], query);
    const isPreferred = (row: typeof Application.Type) => HashSet.has(prefer, row.url.href) && isForm(row);
    const isEnough = rows.some(isPreferred) || (rows.some(isNamed) && HashSet.isSubset(prefer, HashSet.fromIterable(rows.map(hrefOf))));
    const all = isEnough ? rows : [...rows, ...(yield* further)];
    const pools = [Array.dedupeWith(all.filter(isPreferred), sameBundle), Array.dedupeWith(rows.filter(isForm), sameProduct), rows.filter(isNamed), Array.dedupeWith(all.filter(isForm), sameProduct), all.filter(isNamed)];
    const matched = Option.getOrElse(Array.findFirst(pools, Array.isReadonlyArrayNonEmpty), () => {
        const ranked = new Set(rankByName(all, query).map(Struct.get('item')));
        return all.filter((row) => ranked.has(row));
    });
    const first = Array.groupBy(all, Struct.get('product'));
    const found = matched.some(isForm)
        ? matched
        : Array.dedupeWith(
              matched.map((row) => first[row.product]?.[0] ?? row),
              sameProduct,
          );
    const names = Array.groupBy(found, Struct.get('name'));
    const refusal = Array.match(found, {
        onEmpty: () => SearchError.of({ subject: 'application installed or running', query: Option.some(query), candidates: Array.dedupe(all.map(Struct.get('name'))) }),
        onNonEmpty: (several) => SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: 'application', query: Option.some(query), candidates: several.map((row) => (names[row.name]?.length === 1 ? row.name : `${row.name} (${row.url.href})`)) }),
    });
    return yield* Predicate.isTupleOf(found, 1) ? Effect.succeed(found[0]) : refusal;
});
const make = Effect.fnUntraced(function* <E extends Error = never, R = never>(
    lister: (offered: readonly Installation[]) => Effect.Effect<readonly Omit<typeof Application.Type, 'drivenBy'>[], E, R> = (offered) => Effect.succeed(offered.map((installation) => ({ ...installation, product: installation.identifier, channel: Option.none() }))),
) {
    const [server, services, initial] = yield* Effect.all([AutomationClient, Effect.context<R>(), AutomationClient.use(({ installed }) => SubscriptionRef.get(installed))]);
    const list = (found: readonly Installation[], claiming: readonly Installation[] = found) =>
        lister(found.filter(Predicate.not(isBackground))).pipe(
            Effect.provideContext(services),
            Effect.map((rows) => {
                const claimedBy = claimant(claiming);
                return rows.map((row) => ({ ...row, drivenBy: claimedBy(row.identifier) }));
            }),
        );
    const [state, departed] = yield* Effect.all([SubscriptionRef.make(snapshot(yield* list(initial.installations), [])), SubscriptionRef.make(HashMap.empty<string, URL>())]);
    yield* SubscriptionRef.changes(server.installed).pipe(
        Stream.dropWhile((current) => current === initial),
        Stream.mapEffect(({ installations }) => Effect.result(list(installations))),
        Stream.runForEach(Result.match({ onFailure: (error) => Effect.logError('application listing failed, last listing stands', error), onSuccess: (rows) => SubscriptionRef.update(state, ({ kept }) => snapshot(rows, kept)) })),
        Effect.forkScoped,
    );
    yield* SubscriptionRef.changes(server.installed).pipe(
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
    yield* SubscriptionRef.changes(server.running).pipe(
        Stream.runForEach((rows) => SubscriptionRef.update(departed, HashMap.setMany(rows.map(({ instance, url }): readonly [string, URL] => [instance, url])))),
        Effect.forkScoped({ startImmediately: true }),
    );
    const find = Effect.fnUntraced(function* (given: string, prefer?: HashSet.HashSet<string>) {
        const [{ entries, byBundle }, { installations }, instances, seen] = yield* Effect.all([SubscriptionRef.get(state), SubscriptionRef.get(server.installed), SubscriptionRef.get(server.running), SubscriptionRef.get(departed)]);
        const offer = (found: readonly Installation[]) => list(found, [...installations, ...found]);
        const remember = (row: typeof Application.Type) => SubscriptionRef.updateSome(state, ({ listed, kept, byBundle: held }) => (Record.has(held, row.url.href) ? Option.none() : Option.some(snapshot(listed, [...kept, row])))).pipe(Effect.as(row));
        const bundle = Option.firstSomeOf([
            Option.map(
                Array.findFirst(instances, ({ instance }) => instance === given),
                Struct.get('url'),
            ),
            HashMap.get(seen, given),
            decodeLocation(given),
        ]).pipe(
            Option.filter(({ protocol }) => protocol === 'file:'),
            Option.map((url) => (url.pathname.endsWith('/') ? url : new URL(`${url.pathname}/`, url))),
        );
        const search = Effect.suspend(() => {
            const unlisted = Array.differenceWith<Pick<Instance, 'url' | 'identifier' | 'name'>>(sameBundle)(instances, entries);
            const running = rankInstances(Array.dedupeWith(unlisted, sameBundle), given);
            return Effect.all([Effect.map(server.installations({ name: given }), Struct.get('installations')), Effect.filterMapEffect(running, ({ item: { url } }) => server.installation({ url }).pipe(Effect.tapError(Effect.logWarning), Effect.result), { concurrency: 'unbounded' })], { concurrency: 'unbounded' }).pipe(
                Effect.map(([named, active]) => Array.dedupeWith([...named, ...active], sameBundle)),
                Effect.map(Array.differenceWith<Installation>(sameBundle)(entries)),
                Effect.flatMap(offer),
            );
        });
        const locate = Effect.fnUntraced(function* (url: URL) {
            const stated = yield* server.installation({ url }).pipe(Effect.filterOrFail(Predicate.not(isBackground), (entry) => new Cause.IllegalArgumentError(`${entry.name}: activation policy ${entry.activationPolicy}, no window to drive`)));
            const offered = yield* offer([stated]);
            return yield* Effect.fromOption(Option.firstSomeOf([Record.get(byBundle, stated.url.href), Array.head(offered)]), () => SearchError.of({ subject: 'listed application', query: Option.some(given) }));
        });
        return yield* Option.match(bundle, { onNone: () => lookup({ rows: entries, query: given, further: search, prefer }), onSome: (url) => Option.match(Record.get(byBundle, url.href), { onSome: Effect.succeed, onNone: () => locate(url) }) }).pipe(Effect.flatMap(remember));
    });
    return {
        entries: Effect.map(SubscriptionRef.get(state), Struct.get('entries')),
        byBundle: Effect.map(SubscriptionRef.get(state), Struct.get('byBundle')),
        changes: Stream.map(SubscriptionRef.changes(state), Struct.get('entries')),
        find,
        resolve: Effect.fnUntraced(function* (given: string, prefer?: HashSet.HashSet<string>) {
            const row = yield* find(given, prefer);
            return yield* Option.match(row.drivenBy, { onNone: () => Effect.succeed(row), onSome: (owner) => Effect.fail(new Cause.IllegalArgumentError(`${row.name}: driven by MCP server ${owner.server} (${owner.scope})`)) });
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

class ApplicationCatalog extends Context.Service<ApplicationCatalog>()('@rasm/macos-automation/application/catalog.node/ApplicationCatalog', { make }) {
    static readonly layer = <E extends Error = never, R = never>(...given: Parameters<typeof make<E, R>>) => Layer.effect(ApplicationCatalog, make(...given));
    static readonly Location = Location;
    static readonly Application = Application;
    static readonly claimant = claimant;
    static readonly lookup = lookup;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationCatalog };
