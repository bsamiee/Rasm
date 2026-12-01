import { isAbsolute } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Context, Effect, Equivalence, Function, HashSet, Layer, Match, Option, Predicate, Record, Ref, Result, Schema, SchemaGetter, SchemaIssue, type Scope, Stream, Struct, SubscriptionRef } from 'effect';
import type { Installation } from '#/application/installation';
import { Instance } from '#/application/instance';
import { AutomationClient } from '#/client';

// --- [TYPES] ---------------------------------------------------------------------------

interface Entry {
    readonly url: URL;
    readonly identifier: string;
    readonly name: string;
    readonly product: string;
    readonly aliases: readonly string[];
    readonly facts: Record.ReadonlyRecord<string, Schema.Json>;
    readonly claim: Installation['claim'];
}
type Lister<Row extends Omit<Entry, 'claim'>, E extends Error, R> = (offered: readonly Installation[]) => Effect.Effect<readonly Row[], E, R>;
type Listing<Row extends Omit<Entry, 'claim'>, E extends Error> = Effect.Success<ReturnType<typeof make<Row, E, never>>>;

// --- [MODELS] --------------------------------------------------------------------------

const Location = Schema.String.pipe(
    Schema.decodeTo(Schema.instanceOf(URL), {
        decode: SchemaGetter.transformEffect((given: string, options) =>
            Match.value(given).pipe(
                Match.when(URL.canParse, (held) => Effect.succeed(new URL(held))),
                Match.when(isAbsolute, (held) => Effect.succeed(pathToFileURL(held))),
                Match.orElse((held) => Effect.fail(new SchemaIssue.InvalidValue({ message: `${held} is neither a URL nor an absolute path` }, held, options))),
            ),
        ),
        encode: SchemaGetter.transform((url: URL) => url.href),
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class Installed extends Context.Service<Installed, Listing<Omit<Entry, 'claim'>, Error>>()('@rasm/macos-automation/application/installed') {
    static readonly layer = <Row extends Omit<Entry, 'claim'>, E extends Error, R>(lister: Lister<Row, E, R>) => Layer.effect(Installed, make(lister));
    static readonly Class =
        <Self>() =>
        <const Id extends string, Row extends Omit<Entry, 'claim'>, E extends Error, R>(id: Id, lister: Lister<Row, E, R>): Context.ServiceClass<Self, Id, Listing<Row, E>> & { readonly layer: Layer.Layer<Self | Installed, E, AutomationClient | Exclude<R, Scope.Scope>> } =>
            class extends Context.Service<Self, Listing<Row, E>>()(id) {
                static readonly layer = Layer.effectContext(Effect.map(make(lister), (listed) => Context.make(this, listed).pipe(Context.add(Installed, listed))));
            };
    static readonly fromInstallations = (offered: readonly Installation[]) => Effect.succeed(offered.map(({ url, identifier, name, bundleName, version }) => ({ url, identifier, name, product: identifier, aliases: Option.toArray(bundleName), facts: Record.getSomes({ version }) })));
    static readonly Location = Location;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byBundle = Function.memoize(<Row extends Entry>(rows: readonly Row[]) => Record.fromIterableBy(rows, (row) => row.url.href));
const sameBundle = Equivalence.mapInput(Equivalence.String, (row: Entry) => row.url.href);
const instancesOf = (rows: readonly Instance[], holder: { readonly attaches: (instance: Instance) => boolean }) => (row: Pick<Entry, 'url' | 'identifier'>) => {
    const [own, elsewhere] = Array.partition(Option.getOrElse(Record.get(byIdentifier(rows), row.identifier), Array.empty), (each) => (each.url.href === row.url.href ? Result.succeed(each) : Result.fail(each)));
    const [held, foreign] = Array.partition(elsewhere, (each) => (holder.attaches(each) ? Result.succeed(each) : Result.fail(each)));
    return { matched: Array.isReadonlyArrayNonEmpty(own) ? own : held, foreign };
};
const lookup = Effect.fnUntraced(function* <Row extends Entry, E>(rows: readonly Row[], query: string, further: Effect.Effect<readonly Row[], E>) {
    const named = (held: readonly Row[]) => held.filter((row) => Array.containsWith(Unmatched.named)([row.name, row.product, row.identifier, ...row.aliases, row.url.href], query));
    const listed = named(rows);
    const more = Array.isReadonlyArrayEmpty(listed) ? yield* further : [];
    const all = [...rows, ...more];
    const matched = Option.liftPredicate(listed, Array.isReadonlyArrayNonEmpty).pipe(
        Option.orElse(() => Option.liftPredicate(named(more), Array.isReadonlyArrayNonEmpty)),
        Option.orElse(() => Option.liftPredicate(Array.intersection(all, Unmatched.rank(query, all, Struct.get('name'))), Array.isReadonlyArrayNonEmpty)),
    );
    const forms = Array.dedupeWith(
        Option.getOrElse(matched, Array.empty),
        Equivalence.mapInput(Equivalence.String, (row: Entry) => row.product),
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
const byIdentifier = Function.memoize((rows: readonly Instance[]) => Array.groupBy(Record.values(Instance.running(rows)), (each) => each.identifier));
const bundleAt = (given: string) => Option.filter(Schema.decodeOption(Location)(given), ({ protocol }) => protocol === 'file:');
const backgroundOnly = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const claim = <Row extends Omit<Entry, 'claim'>>(claiming: readonly Installation[], rows: readonly Row[]): readonly (Row & Pick<Entry, 'claim'>)[] => {
    const claims = Array.getSomes(claiming.map(Struct.get('claim')));
    return rows.map((row) => ({ ...row, claim: Array.findFirst(claims, ({ prefixes }) => prefixes.some((prefix) => row.identifier.startsWith(prefix))) }));
};
const make = Effect.fnUntraced(function* <Row extends Omit<Entry, 'claim'>, E extends Error, R>(lister: Lister<Row, E, R>) {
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
        const listed = byBundle(rows);
        const bundle = bundleAt(given);
        const stated = yield* Effect.transposeOption(
            Option.map(
                Option.filter(bundle, ({ href }) => !Record.has(listed, href)),
                (url) => server.installation({ url }),
            ),
        );
        yield* Effect.transposeOption(Option.map(Option.filter(stated, backgroundOnly), ({ name, activationPolicy }) => new Cause.IllegalArgumentError(`${name} states activation policy ${activationPolicy}, so it shows no window to drive`)));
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
        const row = yield* Option.match(known, {
            onSome: Effect.succeed,
            onNone: () =>
                Option.match(stated, {
                    onSome: (installation) => Effect.flatMap(unlisted([installation]), Array.match({ onEmpty: () => Unmatched.of({ subject: 'listed application', query: Option.some(given) }), onNonEmpty: (offered) => Effect.succeed(Array.headNonEmpty(offered)) })),
                    onNone: () =>
                        lookup(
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
            Option.match(row.claim, {
                onNone: () => Effect.succeed(row),
                onSome: ({ server: owner, scope }) => new Cause.IllegalArgumentError(`${row.name} is driven by MCP server ${owner} (${scope}), call its tools for this application`),
            }),
        );
    return { entries: SubscriptionRef.get(entries), changes: SubscriptionRef.changes(entries), find, resolve };
});
const Entry = { byBundle, instancesOf, lookup } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entry, Installed };
