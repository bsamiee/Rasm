import { isAbsolute, parse } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Cause, Context, Effect, Equivalence, Function, HashMap, HashSet, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SubscriptionRef, Tuple } from 'effect';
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

const decodeLocation = Schema.decodeOption(Location);

const hrefOf = (row: Pick<Installation, 'url'>) => row.url.href;
const sameBundle = Equivalence.mapInput(Equivalence.String, hrefOf);
const snapshot = (listed: readonly (typeof Application.Type)[], kept: readonly (typeof Application.Type)[]) => {
    const entries = Array.unionWith(listed, kept, sameBundle);
    return { listed, kept, entries, byBundle: Record.fromIterableBy(entries, hrefOf) };
};
const backgroundOnly = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const claimant = (installations: readonly Pick<Installation, 'claim'>[]) => {
    const claims = Array.getSomes(Array.map(installations, ({ claim }) => claim)).flatMap((entry) => entry.prefixes.map((prefix) => [prefix, entry] as const));
    return (identifier: Installation['identifier']) =>
        Option.map(
            Array.findFirst(claims, ([prefix]) => identifier.startsWith(prefix)),
            Tuple.get(1),
        );
};
const stemOf = ({ url }: Pick<Installation, 'url'>) => parse(fileURLToPath(url)).name;
const matchesForm = (row: Installation, query: string) => Array.containsWith(SearchMatcher.default.equivalence)([row.name, stemOf(row), row.identifier, row.url.href], query);
const matchesAny = (row: typeof Application.Type, query: string) => matchesForm(row, query) || Array.containsWith(SearchMatcher.default.equivalence)([row.product, ...Option.toArray(row.bundleName)], query);
const rankByName = SearchMatcher.default.rank({ fields: { name: { value: ({ name }: Pick<Installation, 'name'>) => name, initials: false } } });
const rankInstances = SearchMatcher.default.rank({ fields: { name: { value: (each: Pick<Instance, 'url' | 'identifier' | 'name'>) => [each.identifier, ...Array.fromNullishOr(each.name), stemOf(each)], initials: false } } });
const lookup = Effect.fnUntraced(function* <E>({ rows, query, further, prefer = HashSet.empty() }: { readonly rows: readonly (typeof Application.Type)[]; readonly query: string; readonly further: Effect.Effect<readonly (typeof Application.Type)[], E>; readonly prefer?: HashSet.HashSet<string> | undefined }) {
    const isPreferred = (row: Installation) => HashSet.has(prefer, row.url.href) && matchesForm(row, query);
    const hasPrefer = HashSet.size(prefer) > 0;
    const preferred = hasPrefer ? rows.filter(isPreferred) : [];
    const listed = Array.isReadonlyArrayNonEmpty(preferred) ? preferred : rows.filter((row) => matchesAny(row, query));
    const missingPreferred = hasPrefer && Array.isReadonlyArrayEmpty(preferred) && !HashSet.isSubset(prefer, HashSet.fromIterable(rows.values().map(hrefOf)));
    const more = Array.isReadonlyArrayEmpty(listed) || missingPreferred ? yield* further : [];
    const all = Array.isReadonlyArrayEmpty(more) ? rows : [...rows, ...more];
    const attached = hasPrefer ? Array.dedupeWith([...preferred, ...more.filter(isPreferred)], sameBundle) : [];
    return yield* Array.match(attached, {
        onNonEmpty: (held) => (Predicate.isTupleOf(held, 1) ? Effect.succeed(held[0]) : Effect.fail(SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: 'application', query: Option.some(query), candidates: held.map(hrefOf) }))),
        onEmpty: () => {
            const exact = Array.isReadonlyArrayNonEmpty(listed) ? listed : more.filter((row) => matchesAny(row, query));
            const ranked = Array.isReadonlyArrayNonEmpty(exact) ? new Set(exact) : new Set(rankByName(all, query).map(Struct.get('item')));
            const matched = all.filter((row) => ranked.has(row));
            return Array.match(matched, {
                onEmpty: () => Effect.fail(SearchError.of({ subject: 'application installed or running', query: Option.some(query), candidates: Array.dedupe(all.map(Struct.get('name'))) })),
                onNonEmpty: (found) => {
                    const byForm = found.filter((row) => matchesForm(row, query));
                    const byProduct = Array.isReadonlyArrayNonEmpty(byForm) ? undefined : Array.groupBy(all, Struct.get('product'));
                    const forms = Array.dedupeWith(byProduct === undefined ? byForm : found.map((row) => byProduct[row.product]?.[0] ?? row), Equivalence.mapInput(Equivalence.String, Struct.get('product')));
                    const names = Array.groupBy(forms, Struct.get('name'));
                    return Predicate.isTupleOf(forms, 1) ? Effect.succeed(forms[0]) : Effect.fail(SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: 'application', query: Option.some(query), candidates: forms.map((row) => ((names[row.name]?.length ?? 0) > 1 ? `${row.name} (${row.url.href})` : row.name)) }));
                },
            });
        },
    });
});
const make = Effect.fnUntraced(function* <E extends Error = never, R = never>(
    lister: (offered: readonly Installation[]) => Effect.Effect<readonly Omit<typeof Application.Type, 'drivenBy'>[], E, R> = (offered) => Effect.succeed(offered.map((installation) => ({ ...installation, product: installation.identifier, channel: Option.none() }))),
) {
    const [server, services] = yield* Effect.all([AutomationClient, Effect.context<R>()]);
    const installations = server.installed.pipe(SubscriptionRef.get, Effect.map(Struct.get('installations')));
    const offer = (base: readonly Installation[]) => (found: readonly Installation[]) =>
        lister(found.filter(Predicate.not(backgroundOnly))).pipe(
            Effect.provideContext(services),
            Effect.map((rows) => {
                const claimedBy = claimant([...base, ...found]);
                return rows.map((row) => ({ ...row, drivenBy: claimedBy(row.identifier) }));
            }),
        );
    const list = offer([]);
    const initial = yield* SubscriptionRef.get(server.installed);
    const state = yield* SubscriptionRef.make(snapshot(yield* list(initial.installations), []));
    yield* SubscriptionRef.changes(server.installed).pipe(
        Stream.dropWhile((current) => current === initial),
        Stream.mapEffect(({ installations: updated }) => Effect.result(list(updated))),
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
    const departed = yield* SubscriptionRef.make(HashMap.empty<string, URL>());
    yield* SubscriptionRef.changes(server.running).pipe(
        Stream.runForEach((rows) => SubscriptionRef.update(departed, HashMap.setMany(rows.map(({ instance, url }): readonly [string, URL] => [instance, url])))),
        Effect.forkScoped,
    );
    const remember = (row: typeof Application.Type) => SubscriptionRef.updateSome(state, ({ listed, kept, byBundle }) => (Record.has(byBundle, row.url.href) ? Option.none() : Option.some(snapshot(listed, [...kept, row])))).pipe(Effect.as(row));
    const find = Effect.fnUntraced(function* (given: string, prefer: HashSet.HashSet<string> = HashSet.empty()) {
        const [{ entries, byBundle }, installed, instances, seen] = yield* Effect.all([SubscriptionRef.get(state), installations, SubscriptionRef.get(server.running), SubscriptionRef.get(departed)]);
        const located = Option.firstSomeOf([Array.findFirst(instances, (each) => each.instance === given).pipe(Option.map(Struct.get('url'))), HashMap.get(seen, given)]).pipe(Option.match({ onNone: () => given, onSome: ({ href }) => href }));
        return yield* decodeLocation(located).pipe(
            Option.filter(({ protocol }) => protocol === 'file:'),
            Option.map((url) => (url.pathname.endsWith('/') ? url : new URL(`${url.pathname}/`, url))),
            Option.match({
                onNone: Effect.fnUntraced(function* () {
                    const unlisted = rankInstances(Array.dedupeWith(Array.differenceWith<Pick<Instance, 'url' | 'identifier' | 'name'>>(sameBundle)(instances, entries), sameBundle), given);
                    const further = Effect.all(
                        [Effect.map(server.installations({ name: given }), Struct.get('installations')), Effect.filterMapEffect(unlisted, Function.flow(Struct.get('item'), Struct.pick(['url']), server.installation, Effect.tapError(Effect.logWarning), Effect.result), { concurrency: 'unbounded' })],
                        { concurrency: 'unbounded' },
                    ).pipe(Effect.map(Array.flatten), Effect.map(Record.fromIterableBy<Installation, string>(hrefOf)), Effect.map(Record.values), Effect.map(Array.differenceWith<Installation>(sameBundle)(entries)), Effect.flatMap(offer(installed)));
                    return yield* remember(yield* lookup({ rows: entries, query: given, further, prefer }));
                }),
                onSome: (bundle) =>
                    Option.match(Record.get(byBundle, bundle.href), {
                        onSome: Effect.succeed,
                        onNone: Effect.fnUntraced(function* () {
                            const stated = yield* server.installation({ url: bundle }).pipe(Effect.filterOrFail(Predicate.not(backgroundOnly), (entry) => new Cause.IllegalArgumentError(`${entry.name}: activation policy ${entry.activationPolicy}, no window to drive`)));
                            return yield* Option.match(Record.get(byBundle, stated.url.href), {
                                onSome: Effect.succeed,
                                onNone: () =>
                                    offer(installed)([stated]).pipe(
                                        Effect.flatMap((offered) => Effect.fromOption(Array.head(offered), () => SearchError.of({ subject: 'listed application', query: Option.some(given) }))),
                                        Effect.flatMap(remember),
                                    ),
                            });
                        }),
                    }),
            }),
        );
    });
    return {
        entries: state.pipe(SubscriptionRef.get, Effect.map(Struct.get('entries'))),
        byBundle: state.pipe(SubscriptionRef.get, Effect.map(Struct.get('byBundle'))),
        changes: SubscriptionRef.changes(state).pipe(Stream.map(Struct.get('entries'))),
        find,
        resolve: Effect.fnUntraced(function* (given: string, prefer?: HashSet.HashSet<string>) {
            const row = yield* find(given, prefer);
            return yield* Option.match(row.drivenBy, { onNone: () => Effect.succeed(row), onSome: (owner) => Effect.fail(new Cause.IllegalArgumentError(`${row.name}: driven by MCP server ${owner.server} (${owner.scope})`)) });
        }),
    };
});

class ApplicationCatalog extends Context.Service<ApplicationCatalog>()('@rasm/macos-automation/application/catalog.node/ApplicationCatalog', { make }) {
    static readonly Location = Location;
    static readonly Application = Application;
    static readonly claimant = claimant;
    static readonly lookup = lookup;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationCatalog };
