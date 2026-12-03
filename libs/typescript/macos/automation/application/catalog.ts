import { isAbsolute } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Query } from '@rasm/search/query';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Context, Effect, Equivalence, Function, HashSet, Layer, Match, Option, Predicate, pipe, Record, Ref, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SubscriptionRef } from 'effect';
import { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { AutomationClient } from '#/client';

// --- [TYPES] ---------------------------------------------------------------------------

type Lister<E extends Error, R> = (offered: readonly Installation[]) => Effect.Effect<readonly (typeof ApplicationEntry.Offer.Type)[], E, R>;

// --- [MODELS] --------------------------------------------------------------------------

const Location: Schema.Codec<URL, string> = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(URL), {
        decode: SchemaGetter.transformEffect((given: string, options) =>
            Match.value(given).pipe(
                Match.when(URL.canParse, (held) => Effect.succeed(new URL(held))),
                Match.when(isAbsolute, (held) => Effect.succeed(pathToFileURL(held))),
                Match.orElse((held) => Effect.fail(new SchemaIssue.InvalidValue({ message: `${held}: expected URL or absolute path` }, held, options))),
            ),
        ),
        encode: SchemaGetter.transform((url: URL) => url.href),
    }),
);
class ApplicationEntry extends Schema.Class<ApplicationEntry, { readonly brand: unique symbol }>('ApplicationEntry')({
    ...Installation.fields,
    product: Schema.String,
    channel: Schema.OptionFromOptionalKey(Schema.Literals(['release', 'beta'])),
    drivenBy: Installation.fields.claim,
}) {
    static readonly Offer = Schema.Struct(Struct.omit(ApplicationEntry.fields, ['drivenBy']));
    static readonly names = (row: ApplicationEntry, query: string) => Array.containsWith(Query.Equivalence)([row.name, row.identifier, row.url.href], query);
    static readonly byBundle = Function.memoize((rows: readonly ApplicationEntry[]) => Record.fromIterableBy(rows, (row) => row.url.href));
    static readonly instancesOf = (rows: readonly Instance[], holder: { readonly attaches: (instance: Instance) => boolean }) => (row: Pick<ApplicationEntry, 'url' | 'identifier'>) => {
        const [own, elsewhere] = Array.partition(Option.getOrElse(Record.get(byIdentifier(rows), row.identifier), Array.empty), (each) => (each.url.href === row.url.href ? Result.succeed(each) : Result.fail(each)));
        const [held, foreign] = Array.partition(elsewhere, (each) => (holder.attaches(each) ? Result.succeed(each) : Result.fail(each)));
        return { matched: Array.isReadonlyArrayNonEmpty(own) ? own : held, foreign };
    };
    static readonly lookup = Effect.fnUntraced(function* <E>(rows: readonly ApplicationEntry[], query: string, further: Effect.Effect<readonly ApplicationEntry[], E>) {
        const named = (held: readonly ApplicationEntry[]) => held.filter((row) => ApplicationEntry.names(row, query) || Array.containsWith(Query.Equivalence)([row.product, ...Option.toArray(row.bundleName)], query));
        const listed = named(rows);
        const more = Array.isReadonlyArrayEmpty(listed) ? yield* further : [];
        const all = [...rows, ...more];
        const matched = Option.liftPredicate(listed, Array.isReadonlyArrayNonEmpty).pipe(
            Option.orElse(() => Option.liftPredicate(named(more), Array.isReadonlyArrayNonEmpty)),
            Option.orElse(() => pipe(all, Array.intersection(Query.rank(query, all, (row) => [row.name])), Option.liftPredicate(Array.isArrayNonEmpty))),
        );
        const forms = Array.dedupeWith(
            Option.getOrElse(matched, Array.empty).map((row) =>
                ApplicationEntry.names(row, query)
                    ? row
                    : Option.getOrElse(
                          Array.findFirst(all, ({ product }) => product === row.product),
                          () => row,
                      ),
            ),
            Equivalence.mapInput(Equivalence.String, (row: ApplicationEntry) => row.product),
        );
        return Predicate.isTupleOf(forms, 1)
            ? forms[0]
            : yield* Unmatched.of({
                  query: Option.some(query),
                  ...Option.match(matched, {
                      onNone: () => ({ subject: 'application in the application folders, the Spotlight index, or the running applications', candidates: Array.dedupe(all.map(Struct.get('name'))) }),
                      onSome: () => ({ subject: 'single application', candidates: forms.map(Struct.get('name')) }),
                  }),
              });
    });
}

// --- [SERVICES] ------------------------------------------------------------------------

class ApplicationCatalog extends Context.Service<ApplicationCatalog, Effect.Success<ReturnType<typeof make<Error, never>>>>()('@rasm/macos-automation/application/catalog/ApplicationCatalog') {
    static readonly layer = <E extends Error, R>(lister: Lister<E, R>) => Layer.effect(ApplicationCatalog, make(lister));
    static readonly fromInstallations: Lister<never, never> = (offered) => Effect.succeed(offered.map((installation) => ({ ...installation, product: installation.identifier, channel: Option.none() })));
    static readonly Location = Location;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byIdentifier = Function.memoize((rows: readonly Instance[]) => Array.groupBy(Record.values(Instance.running(rows)), (each) => each.identifier));
const sameBundle = Equivalence.mapInput(Equivalence.String, (row: ApplicationEntry) => row.url.href);
const bundleAt = (given: string) => Option.filter(Schema.decodeOption(Location)(given), ({ protocol }) => protocol === 'file:');
const backgroundOnly = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const claim = (claiming: readonly Installation[], rows: readonly (typeof ApplicationEntry.Offer.Type)[]) => {
    const claims = Array.getSomes(claiming.map(Struct.get('claim')));
    return rows.map((row) => ApplicationEntry.make({ ...row, drivenBy: Array.findFirst(claims, ({ prefixes }) => prefixes.some((prefix) => row.identifier.startsWith(prefix))) }));
};
const make = Effect.fnUntraced(function* <E extends Error, R>(lister: Lister<E, R>) {
    const [server, services] = yield* Effect.all([AutomationClient, Effect.context<R>()]);
    const installations = Effect.map(SubscriptionRef.get(server.installed), Struct.get('installations'));
    const offer = (claiming: readonly Installation[], found: readonly Installation[]) =>
        Effect.map(
            Effect.updateContext(lister(found.filter(Predicate.not(backgroundOnly))), (current: Context.Context<never>) => Context.merge(current, services)),
            (rows) => claim(claiming, rows),
        );
    const list = Effect.flatMap(installations, (installed) => offer(installed, installed));
    const [entries, resolved] = yield* Effect.flatMap(list, (rows) => Effect.all([SubscriptionRef.make(rows), Ref.make<typeof rows>([])]));
    yield* SubscriptionRef.changes(server.installed).pipe(
        Stream.drop(1),
        Stream.runForEach(() =>
            Effect.catch(
                Effect.flatMap(Effect.all([list, Ref.get(resolved)]), ([rows, kept]) => SubscriptionRef.set(entries, Array.unionWith(rows, kept, sameBundle))),
                (failure) => Effect.logError('Application listing failed, the last listing stands', failure),
            ),
        ),
        Effect.forkScoped,
    );
    yield* Effect.forkScoped(
        Stream.runForEach(
            Stream.mapAccum(SubscriptionRef.changes(server.installed), HashSet.empty<string>, (logged, { unreadable }) => [HashSet.union(logged, HashSet.fromIterable(unreadable.map(Struct.get('subject')))), unreadable.filter(({ subject }) => !HashSet.has(logged, subject))]),
            (failure) => Effect.logWarning('Application bundle left out of the listing', Cause.fail(failure)),
        ),
    );
    const find = Effect.fnUntraced(function* (given: string) {
        const [rows, installed, instances] = yield* Effect.all([SubscriptionRef.get(entries), installations, SubscriptionRef.get(server.running)]);
        const listed = ApplicationEntry.byBundle(rows);
        const bundle = bundleAt(given);
        const stated = yield* Effect.transposeOption(
            Option.map(
                Option.filter(bundle, ({ href }) => !Record.has(listed, href)),
                (url) => server.installation({ url }),
            ),
        );
        yield* Effect.transposeOption(Option.map(Option.filter(stated, backgroundOnly), ({ name, activationPolicy }) => new Cause.IllegalArgumentError(`${name}: activation policy ${activationPolicy}, no window to drive`)));
        const unlisted = (found: readonly Installation[]) => {
            const fresh = Record.values(
                Record.fromIterableBy(
                    found.filter((each) => !Record.has(listed, each.url.href)),
                    (each) => each.url.href,
                ),
            );
            return offer([...installed, ...fresh], fresh);
        };
        const outside = Array.dedupe(instances.map(({ url }) => url.href).filter((href) => !Record.has(listed, href)));
        const searched = Effect.all([Effect.map(server.installations({ name: given }), Struct.get('installations')), Effect.filterMapEffect(outside, (href) => Effect.result(Effect.tapError(server.installation({ url: new URL(href) }), Effect.logWarning)), { concurrency: 'unbounded' })], {
            concurrency: 'unbounded',
        });
        const known = Option.flatMap(
            Option.orElse(Option.map(stated, Struct.get('url')), () => bundle),
            ({ href }) => Record.get(listed, href),
        );
        const missing = () => Unmatched.of({ subject: 'listed application', query: Option.some(given) });
        const row = yield* Option.match(known, {
            onSome: Effect.succeed,
            onNone: () =>
                Option.match(stated, {
                    onSome: (installation) => Effect.flatMap(unlisted([installation]), (offered) => Effect.fromOption(Array.head(offered), missing)),
                    onNone: () =>
                        ApplicationEntry.lookup(
                            rows,
                            given,
                            Effect.flatMap(searched, (found) => unlisted(found.flat())),
                        ),
                }),
        });
        const keep = (held: typeof rows) => Array.unionWith(held, [row], sameBundle);
        yield* Effect.when(Effect.andThen(Ref.update(resolved, keep), SubscriptionRef.update(entries, keep)), Effect.succeed(!Record.has(listed, row.url.href)));
        return row;
    });
    const resolve = (given: string) =>
        Effect.flatMap(find(given), (row) =>
            Option.match(row.drivenBy, {
                onNone: () => Effect.succeed(row),
                onSome: ({ server: owner, scope }) => new Cause.IllegalArgumentError(`${row.name}: driven by MCP server ${owner} (${scope})`),
            }),
        );
    return { entries: SubscriptionRef.get(entries), changes: SubscriptionRef.changes(entries), find, resolve };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationCatalog, ApplicationEntry };
