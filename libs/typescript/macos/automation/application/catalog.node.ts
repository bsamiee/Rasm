import { isAbsolute } from 'node:path';
import { pathToFileURL } from 'node:url';
import { SearchError } from '@rasm/search/errors';
import { Query } from '@rasm/search/query';
import { Array, Cause, Context, Effect, Equivalence, Function, HashSet, Layer, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SubscriptionRef, Tuple } from 'effect';
import { Installation } from '#/application/installation';
import { AutomationClient } from '#/client.node';

// --- [TYPES] ---------------------------------------------------------------------------

type Lister<E extends Error, R> = (offered: readonly Installation[]) => Effect.Effect<readonly Omit<Application, 'drivenBy'>[], E, R>;

// --- [MODELS] --------------------------------------------------------------------------

const Location: Schema.Codec<URL, string> = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(URL), {
        decode: SchemaGetter.transformEffect((given: string, options) => {
            const parsed = URL.parse(given) ?? (isAbsolute(given) ? pathToFileURL(given) : undefined);
            return parsed === undefined ? Effect.fail(new SchemaIssue.InvalidValue({ message: `${given}: expected URL or absolute path` }, given, options)) : Effect.succeed(parsed);
        }),
        encode: SchemaGetter.transform((url: URL) => url.href),
    }),
);
class Application extends Schema.Opaque<Application>()(Schema.Struct({ ...Installation.fields, product: Schema.String, channel: Schema.OptionFromOptionalKey(Schema.Literals(['release', 'beta'])), drivenBy: Installation.fields.claim })) {}

// --- [SERVICES] ------------------------------------------------------------------------

class ApplicationCatalog extends Context.Service<ApplicationCatalog, Effect.Success<ReturnType<typeof make<Error, never>>>>()('@rasm/macos-automation/application/catalog.node/ApplicationCatalog') {
    static readonly fromInstallations: Lister<never, never> = (offered) => Effect.succeed(offered.map((installation) => ({ ...installation, product: installation.identifier, channel: Option.none() })));
    static readonly Location = Location;
    static readonly Application = Application;
    static readonly lookup = <E>(request: Parameters<typeof lookup<E>>[0]) => lookup(request);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeLocation = Schema.decodeOption(Location);

const hrefOf = (row: Pick<Installation, 'url'>) => row.url.href;
const indexByBundle = Function.memoize((rows: readonly Application[]) => Record.fromIterableBy(rows, hrefOf));
const sameBundle = Equivalence.mapInput(Equivalence.String, hrefOf);
const currentEntries = Function.memoize(({ listed, kept }: { readonly listed: readonly Application[]; readonly kept: readonly Application[] }) => Array.unionWith(listed, kept, sameBundle));
const backgroundOnly = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const matchesForm = (row: Application, query: string) => Array.containsWith(Query.default.equivalence)([row.name, row.identifier, row.url.href], query);
const matchesAny = (row: Application, query: string) => matchesForm(row, query) || Array.containsWith(Query.default.equivalence)([row.product, ...Option.toArray(row.bundleName)], query);
const lookup = Effect.fnUntraced(function* <E>({ rows, query, further, prefer = HashSet.empty() }: { readonly rows: readonly Application[]; readonly query: string; readonly further: Effect.Effect<readonly Application[], E>; readonly prefer?: HashSet.HashSet<string> | undefined }) {
    const isPreferred = (row: Application) => HashSet.has(prefer, row.url.href) && matchesForm(row, query);
    const hasPrefer = HashSet.size(prefer) > 0;
    const preferred = hasPrefer ? rows.filter(isPreferred) : [];
    const listed = Array.isReadonlyArrayNonEmpty(preferred) ? preferred : rows.filter((row) => matchesAny(row, query));
    const missingPreferred = hasPrefer && Array.isReadonlyArrayEmpty(preferred) && HashSet.some(prefer, (href) => !Record.has(indexByBundle(rows), href));
    const more = Array.isReadonlyArrayEmpty(listed) || missingPreferred ? yield* further : [];
    const all = Array.isReadonlyArrayEmpty(more) ? rows : [...rows, ...more];
    const attached = hasPrefer ? Array.dedupeWith([...preferred, ...more.filter(isPreferred)], sameBundle) : [];
    return yield* Array.match(attached, {
        onNonEmpty: (held) => (Predicate.isTupleOf(held, 1) ? Effect.succeed(held[0]) : Effect.fail(SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: 'application', query: Option.some(query), candidates: held.map(hrefOf) }))),
        onEmpty: () => {
            const exact = Array.isReadonlyArrayNonEmpty(listed) ? listed : more.filter((row) => matchesAny(row, query));
            const ranked = Array.isReadonlyArrayNonEmpty(exact) ? new Set(exact) : new Set(Query.default.index(all, (row) => [row.name]).rank(query));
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
const make = Effect.fnUntraced(function* <E extends Error, R>(lister: Lister<E, R>) {
    const [server, services] = yield* Effect.all([AutomationClient, Effect.context<R>()]);
    const installations = server.installed.pipe(SubscriptionRef.get, Effect.map(Struct.get('installations')));
    const offer = (base: readonly Installation[]) => (found: readonly Installation[]) =>
        lister(found.filter(Predicate.not(backgroundOnly))).pipe(
            Effect.updateContext((current: Context.Context<never>) => Context.merge(current, services)),
            Effect.map((rows): readonly Application[] => {
                const byPrefix = Array.filterMap([...base, ...found], ({ claim }) => Result.fromOption(claim, Function.constVoid)).flatMap((entry) => entry.prefixes.map((prefix) => [prefix, entry] as const));
                return rows.map((row) => ({
                    ...row,
                    drivenBy: Option.map(
                        Array.findFirst(byPrefix, ([prefix]) => row.identifier.startsWith(prefix)),
                        Tuple.get(1),
                    ),
                }));
            }),
        );
    const list = Effect.flatMap(installations, offer([]));
    const state = yield* SubscriptionRef.make({ listed: yield* list, kept: Array.empty<Application>() });
    yield* SubscriptionRef.changes(server.installed).pipe(
        Stream.drop(1),
        Stream.mapEffect(() => Effect.result(list)),
        Stream.runForEach(
            Result.match({
                onFailure: (error) => Effect.logError('application listing failed, last listing stands', error),
                onSuccess: (rows) => SubscriptionRef.update(state, Struct.evolve({ listed: Function.constant(rows) })),
            }),
        ),
        Effect.forkScoped,
    );
    yield* SubscriptionRef.changes(server.installed).pipe(
        Stream.map(Struct.get('unreadable')),
        Stream.flattenIterable,
        Stream.mapAccum(HashSet.empty<string>, (logged, failure) => (HashSet.has(logged, failure.subject) ? [logged, []] : [HashSet.add(logged, failure.subject), [failure]])),
        Stream.runForEach((failure) => Effect.logWarning('application bundle left out of listing', Cause.fail(failure))),
        Effect.forkScoped,
    );
    const remember = (listed: Record.ReadonlyRecord<string, Application>, row: Application) => (Record.has(listed, row.url.href) ? Effect.succeed(row) : SubscriptionRef.update(state, Struct.evolve({ kept: (held) => Array.unionWith(held, [row], sameBundle) })).pipe(Effect.as(row)));
    const find = Effect.fnUntraced(function* (given: string, prefer: HashSet.HashSet<string> = HashSet.empty()) {
        const [snapshot, installed, instances] = yield* Effect.all([SubscriptionRef.get(state), installations, SubscriptionRef.get(server.running)]);
        const rows = currentEntries(snapshot);
        const listed = indexByBundle(rows);
        return yield* decodeLocation(given).pipe(
            Option.filter(({ protocol }) => protocol === 'file:'),
            Option.match({
                onNone: Effect.fnUntraced(function* () {
                    const unlisted = Array.dedupeWith(Array.differenceWith<Pick<Installation, 'url'>>(sameBundle)(instances, rows), sameBundle);
                    const further = Effect.all([Effect.map(server.installations({ name: given }), Struct.get('installations')), Effect.filterMapEffect(unlisted, Function.flow(Struct.pick(['url']), server.installation, Effect.tapError(Effect.logWarning), Effect.result), { concurrency: 'unbounded' })], {
                        concurrency: 'unbounded',
                    }).pipe(Effect.map(Array.flatten), Effect.map(Record.fromIterableBy<Installation, string>(hrefOf)), Effect.map(Record.values), Effect.map(Array.differenceWith<Installation>(sameBundle)(rows)), Effect.flatMap(offer(installed)));
                    return yield* remember(listed, yield* lookup({ rows, query: given, further, prefer }));
                }),
                onSome: (bundle) =>
                    Option.match(Record.get(listed, bundle.href), {
                        onSome: Effect.succeed,
                        onNone: Effect.fnUntraced(function* () {
                            const stated = yield* server.installation({ url: bundle }).pipe(Effect.filterOrFail(Predicate.not(backgroundOnly), (entry) => new Cause.IllegalArgumentError(`${entry.name}: activation policy ${entry.activationPolicy}, no window to drive`)));
                            return yield* Option.match(Record.get(listed, stated.url.href), {
                                onSome: Effect.succeed,
                                onNone: () =>
                                    offer(installed)([stated]).pipe(
                                        Effect.flatMap((offered) => Effect.fromOption(Array.head(offered), () => SearchError.of({ subject: 'listed application', query: Option.some(given) }))),
                                        Effect.flatMap((head) => remember(listed, head)),
                                    ),
                            });
                        }),
                    }),
            }),
        );
    });
    const entries = state.pipe(SubscriptionRef.get, Effect.map(currentEntries));
    return {
        entries,
        byBundle: Effect.map(entries, indexByBundle),
        changes: SubscriptionRef.changes(state).pipe(Stream.map(currentEntries)),
        find,
        resolve: Effect.fnUntraced(function* (given: string, prefer?: HashSet.HashSet<string>) {
            const row = yield* find(given, prefer);
            return yield* Option.match(row.drivenBy, {
                onNone: () => Effect.succeed(row),
                onSome: (owner) => Effect.fail(new Cause.IllegalArgumentError(`${row.name}: driven by MCP server ${owner.server} (${owner.scope})`)),
            });
        }),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const applicationCatalogLayer = <E extends Error, R>(lister: Lister<E, R>) => Layer.effect(ApplicationCatalog, make(lister));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationCatalog, applicationCatalogLayer };
