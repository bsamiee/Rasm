import { isAbsolute } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Query } from '@rasm/search/query';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Context, Effect, Equivalence, Function, HashSet, Layer, Option, Predicate, Record, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SubscriptionRef, Tuple } from 'effect';
import type { Installation } from '#/application/installation';
import { AutomationClient } from '#/client';

// --- [TYPES] ---------------------------------------------------------------------------

type ApplicationOffer = Installation & {
    readonly product: string;
    readonly channel: Option.Option<'release' | 'beta'>;
};
type Application = ApplicationOffer & {
    readonly drivenBy: Installation['claim'];
};
type Lister<E extends Error, R> = (offered: readonly Installation[]) => Effect.Effect<readonly ApplicationOffer[], E, R>;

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

// --- [SERVICES] ------------------------------------------------------------------------

class ApplicationCatalog extends Context.Service<ApplicationCatalog, Effect.Success<ReturnType<typeof make<Error, never>>>>()('@rasm/macos-automation/application/catalog/ApplicationCatalog') {
    static readonly layer = <E extends Error, R>(lister: Lister<E, R>) => Layer.effect(ApplicationCatalog, make(lister));
    static readonly fromInstallations: Lister<never, never> = (offered) => Effect.succeed(offered.map((installation) => ({ ...installation, product: installation.identifier, channel: Option.none() })));
    static readonly Location = Location;
    static readonly lookup = <E>(rows: readonly Application[], query: string, further: Effect.Effect<readonly Application[], E>, prefer?: HashSet.HashSet<string>) => lookup(rows, query, further, prefer);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hrefOf = (row: Pick<Installation, 'url'>) => row.url.href;
const indexByBundle = Function.memoize((rows: readonly Application[]) => Record.fromIterableBy(rows, hrefOf));
const sameBundle = Equivalence.mapInput(Equivalence.String, hrefOf);
const currentEntries = Function.memoize(({ listed, kept }: { readonly listed: readonly Application[]; readonly kept: readonly Application[] }) => Array.unionWith(listed, kept, sameBundle));
const bundleAt = (given: string) => Option.filter(Schema.decodeOption(Location)(given), ({ protocol }) => protocol === 'file:');
const backgroundOnly = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const matchesForm = (row: Application, query: string) => Array.containsWith(Query.Equivalence)([row.name, row.identifier, row.url.href], query);
const matchesAny = (row: Application, query: string) => matchesForm(row, query) || Array.containsWith(Query.Equivalence)([row.product, ...Option.toArray(row.bundleName)], query);
const claim = (claiming: readonly Installation[], rows: readonly ApplicationOffer[]): readonly Application[] => {
    const byPrefix = Array.getSomes(claiming.map(Struct.get('claim'))).flatMap((entry) => entry.prefixes.map((prefix) => [prefix, entry] as const));
    return rows.map((row) => ({
        ...row,
        drivenBy: Option.map(
            Array.findFirst(byPrefix, ([prefix]) => row.identifier.startsWith(prefix)),
            Tuple.get(1),
        ),
    }));
};
const lookup = Effect.fnUntraced(function* <E>(rows: readonly Application[], query: string, further: Effect.Effect<readonly Application[], E>, prefer: HashSet.HashSet<string> = HashSet.empty()) {
    const hasPrefer = HashSet.size(prefer) > 0;
    const preferred = hasPrefer ? rows.filter((row) => HashSet.has(prefer, row.url.href) && matchesForm(row, query)) : [];
    const listed = Array.isReadonlyArrayNonEmpty(preferred) ? preferred : rows.filter((row) => matchesAny(row, query));
    const listedHrefs = new Set(rows.map(hrefOf));
    const missingPreferred = hasPrefer && Array.isReadonlyArrayEmpty(preferred) && HashSet.some(prefer, (href) => !listedHrefs.has(href));
    const more = Array.isReadonlyArrayEmpty(listed) || missingPreferred ? yield* further : [];
    const all = [...rows, ...more];
    const preferredMore = hasPrefer ? more.filter((row) => HashSet.has(prefer, row.url.href) && matchesForm(row, query)) : [];
    const attached = [...preferred, ...preferredMore];
    if (Array.isReadonlyArrayNonEmpty(attached)) {
        const distinct = Array.dedupeWith(attached, sameBundle);
        return Predicate.isTupleOf(distinct, 1) ? distinct[0] : yield* Unmatched.of({ query: Option.some(query), subject: 'single application', candidates: distinct.map(hrefOf) });
    }
    const exact = Array.isReadonlyArrayNonEmpty(listed) ? listed : more.filter((row) => matchesAny(row, query));
    const ranked = Array.isReadonlyArrayNonEmpty(exact) ? new Set<Application>() : new Set(Query.rank(query, all, (row) => [row.name]));
    const matched = Array.isReadonlyArrayNonEmpty(exact) ? exact : all.filter((row) => ranked.has(row));
    if (Array.isReadonlyArrayEmpty(matched)) {
        return yield* Unmatched.of({ query: Option.some(query), subject: 'application installed or running', candidates: Array.dedupe(all.map(Struct.get('name'))) });
    }
    const byForm = matched.filter((row) => matchesForm(row, query));
    const narrowed = Array.isReadonlyArrayNonEmpty(byForm) ? byForm : matched;
    const byProduct = Array.groupBy(all, Struct.get('product'));
    const forms = Array.dedupeWith(
        narrowed.map((row) => (matchesForm(row, query) ? row : (byProduct[row.product]?.[0] ?? row))),
        Equivalence.mapInput(Equivalence.String, Struct.get('product')),
    );
    if (Predicate.isTupleOf(forms, 1)) {
        return forms[0];
    }
    const names = Array.groupBy(forms, Struct.get('name'));
    return yield* Unmatched.of({ query: Option.some(query), subject: 'single application', candidates: forms.map((row) => ((names[row.name]?.length ?? 0) > 1 ? `${row.name} (${row.url.href})` : row.name)) });
});
const make = Effect.fnUntraced(function* <E extends Error, R>(lister: Lister<E, R>) {
    const [server, services] = yield* Effect.all([AutomationClient, Effect.context<R>()]);
    const installations = Effect.map(SubscriptionRef.get(server.installed), Struct.get('installations'));
    const offer = (claiming: readonly Installation[], found: readonly Installation[]) =>
        lister(found.filter(Predicate.not(backgroundOnly))).pipe(
            Effect.updateContext((current: Context.Context<never>) => Context.merge(current, services)),
            Effect.map((rows) => claim(claiming, rows)),
        );
    const list = Effect.flatMap(installations, (installed) => offer(installed, installed));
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
        const bundle = Option.getOrUndefined(bundleAt(given));
        if (bundle === undefined) {
            const unlistedUrls = [...new Set(instances.map(hrefOf)).difference(new Set(Record.keys(listed)))];
            const further = Effect.all([Effect.map(server.installations({ name: given }), Struct.get('installations')), Effect.filterMapEffect(unlistedUrls, (href) => Effect.result(Effect.tapError(server.installation({ url: new URL(href) }), Effect.logWarning)), { concurrency: 'unbounded' })], {
                concurrency: 'unbounded',
            }).pipe(
                Effect.map(Array.flatten),
                Effect.map(Record.fromIterableBy<Installation, string>(hrefOf)),
                Effect.map(Record.values),
                Effect.map(Array.filter((each) => !Record.has(listed, each.url.href))),
                Effect.flatMap((fresh) => offer([...installed, ...fresh], fresh)),
            );
            const row = yield* lookup(rows, given, further, prefer);
            return yield* remember(listed, row);
        }
        const direct = listed[bundle.href];
        if (direct !== undefined) {
            return direct;
        }
        const stated = yield* server.installation({ url: bundle });
        if (backgroundOnly(stated)) {
            return yield* new Cause.IllegalArgumentError(`${stated.name}: activation policy ${stated.activationPolicy}, no window to drive`);
        }
        const known = listed[stated.url.href];
        if (known !== undefined) {
            return known;
        }
        const [head] = yield* offer([...installed, stated], [stated]);
        if (head === undefined) {
            return yield* Unmatched.of({ subject: 'listed application', query: Option.some(given) });
        }
        return yield* remember(listed, head);
    });
    const resolve = Effect.fnUntraced(function* (given: string, prefer?: HashSet.HashSet<string>) {
        const row = yield* find(given, prefer);
        const owner = Option.getOrUndefined(row.drivenBy);
        if (owner !== undefined) {
            return yield* new Cause.IllegalArgumentError(`${row.name}: driven by MCP server ${owner.server} (${owner.scope})`);
        }
        return row;
    });
    const entries = Effect.map(SubscriptionRef.get(state), currentEntries);
    return { entries, byBundle: Effect.map(entries, indexByBundle), changes: SubscriptionRef.changes(state).pipe(Stream.map(currentEntries)), find, resolve };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationCatalog };
