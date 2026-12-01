import { isAbsolute } from 'node:path';
import { pathToFileURL } from 'node:url';
import { Unmatched } from '@rasm/search/unmatched';
import { Array, Cause, Context, Effect, Equivalence, Function, HashSet, Layer, Match, Option, Predicate, Record, Ref, Result, Schema, SchemaGetter, SchemaIssue, Stream, Struct, SubscriptionRef } from 'effect';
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
type Lister<E, R> = (offered: readonly Installation[]) => Effect.Effect<readonly Omit<Entry, 'claim'>[], E, R>;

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

class Installed extends Context.Service<Installed>()('@rasm/macos-automation/application/installed', {
    make: Effect.fnUntraced(function* <E, R>(lister: Lister<E, R>) {
        const server = yield* AutomationClient;
        const installations = Effect.map(SubscriptionRef.get(server.installed), Struct.get('installations'));
        const list = Effect.gen(function* () {
            const installed = yield* installations;
            return claim(installed, yield* lister(installed.filter(Predicate.not(backgroundOnly))));
        });
        const [entries, resolved] = yield* Effect.flatMap(list, (rows) => Effect.all([SubscriptionRef.make(rows), Ref.make(Array.empty<Entry>())]));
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
            const [rows, installed, instances, stated] = yield* Effect.all([SubscriptionRef.get(entries), installations, SubscriptionRef.get(server.running), Effect.transposeOption(Option.map(bundleAt(given), (url) => server.installation({ url })))]);
            const listed = byBundle(rows);
            const offered = unlisted(listed, installed);
            const outside = Array.dedupe(instances.map(({ url }) => url.href).filter((href) => !Record.has(listed, href)));
            const searched = Effect.all([Effect.map(server.installations({ name: given }), Struct.get('installations')), Effect.filterMapEffect(outside, (href) => Effect.result(Effect.tapError(server.installation({ url: new URL(href) }), Effect.logWarning)), { concurrency: 'unbounded' })], {
                concurrency: 'unbounded',
            });
            const row = yield* Option.match(stated, {
                onSome: (installation) =>
                    Effect.fromOption(
                        Option.orElse(Record.get(listed, installation.url.href), () => Array.head(offered([installation]))),
                        () => new Cause.IllegalArgumentError(`${installation.name} states activation policy ${installation.activationPolicy}, so it shows no window to drive`),
                    ),
                onNone: () =>
                    lookup(
                        rows,
                        given,
                        Effect.map(searched, (found) => offered(found.flat())),
                    ),
            });
            const keep = (held: readonly Entry[]) => Array.unionWith(held, [row], sameBundle);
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
        return { entries, find, resolve };
    }),
}) {
    static readonly layer = <E, R>(lister: Lister<E, R>) => Layer.effect(Installed, Installed.make(lister));
    static readonly fromInstallations = (offered: readonly Installation[]) => Effect.succeed(entriesOf(offered));
    static readonly Location = Location;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byBundle = Function.memoize((rows: readonly Entry[]) => Record.fromIterableBy(rows, (row) => row.url.href));
const sameBundle = Equivalence.mapInput(Equivalence.String, (row: Entry) => row.url.href);
const instancesOf = (rows: readonly Instance[], holder: { readonly attaches: (instance: Instance) => boolean }) => (row: Pick<Entry, 'url' | 'identifier'>) => {
    const [own, elsewhere] = Array.partition(Option.getOrElse(Record.get(byIdentifier(rows), row.identifier), Array.empty), (each) => (each.url.href === row.url.href ? Result.succeed(each) : Result.fail(each)));
    const [held, foreign] = Array.partition(elsewhere, (each) => (holder.attaches(each) ? Result.succeed(each) : Result.fail(each)));
    return { matched: Array.isReadonlyArrayNonEmpty(own) ? own : held, foreign };
};
const lookup = Effect.fnUntraced(function* <E>(rows: readonly Entry[], query: string, further: Effect.Effect<readonly Entry[], E>) {
    const named = (held: readonly Entry[]) => held.filter((row) => Array.containsWith(Unmatched.named)([row.name, row.product, row.identifier, ...row.aliases, row.url.href], query));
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
const unlisted = (listed: Record.ReadonlyRecord<string, Entry>, installed: readonly Installation[]) => (found: readonly Installation[]) => {
    const fresh = Record.values(
        Record.fromIterableBy(
            found.filter((each) => !backgroundOnly(each) && !Record.has(listed, each.url.href)),
            (each) => each.url.href,
        ),
    );
    return claim([...installed, ...fresh], entriesOf(fresh));
};
const byIdentifier = Function.memoize((rows: readonly Instance[]) => Array.groupBy(Record.values(Instance.running(rows)), (each) => each.identifier));
const bundleAt = (given: string) => Option.filter(Schema.decodeOption(Location)(given), ({ protocol }) => protocol === 'file:');
const claim = (installed: readonly Installation[], rows: readonly Omit<Entry, 'claim'>[]): readonly Entry[] => {
    const claims = Array.getSomes(installed.map(Struct.get('claim')));
    return rows.map((row): Entry => ({ ...row, claim: Array.findFirst(claims, ({ prefixes }) => prefixes.some((prefix) => row.identifier.startsWith(prefix))) }));
};
const entriesOf = (offered: readonly Installation[]) => offered.map(({ url, identifier, name, bundleName, version }) => ({ url, identifier, name, product: identifier, aliases: Option.toArray(bundleName), facts: Record.getSomes({ version }) }));
const backgroundOnly = ({ activationPolicy }: Installation) => activationPolicy === 'prohibited';
const Entry = { byBundle, instancesOf, lookup } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Entry, Installed };
