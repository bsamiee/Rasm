import type { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Server } from '@rasm/mcp/server';
import { SearchError } from '@rasm/search/errors';
import { Query } from '@rasm/search/query';
import { Array, Context, Data, DateTime, Effect, Function, HashMap, HashSet, Match, Option, Order, Predicate, pipe, Record, Result, Schema, String, Struct } from 'effect';
import type { Rpc, RpcGroup } from 'effect/rpc';
import { AutomationToolsError } from '#/errors';
import type { Target } from '#/target';

// --- [TYPES] ---------------------------------------------------------------------------

type Current = Effect.Success<typeof Target.current>;
type Container = typeof Element.cases.container.Type;
type Stored = typeof InterfaceMap.Entry.Type;
type Remembered = { readonly locator: string } & (({ readonly _tag: 'container' } & Stored['container']) | ({ readonly _tag: 'control' } & Stored['controls'][string]));
type Node = { readonly token: Option.Option<string>; readonly name: Option.Option<string>; readonly value: Option.Option<typeof Element.AttributeValue.Type | typeof Element.Value.Type>; readonly above: readonly string[]; readonly path: Option.Option<string> } & (
    | { readonly live: true; readonly element: Element; readonly containers: Array.NonEmptyReadonlyArray<Container> }
    | { readonly live: false; readonly element: Remembered; readonly containers: Array.NonEmptyReadonlyArray<Extract<Remembered, { readonly _tag: 'container' }>> }
);

// --- [CONSTANTS] -----------------------------------------------------------------------

const APPLICATION = Element.ReadScope.cases.application.make({});

// --- [SERVICES] ------------------------------------------------------------------------

const Last = Context.Reference<Option.Option<InterfaceIndex>>('@rasm/automation-tools/handle/interface-index/Last', { defaultValue: Option.none });
const Source = Context.Reference<
    (row: Current['row']) => Effect.Effect<
        Option.Option<{
            readonly [Request in RpcGroup.Rpcs<typeof InterfaceDescription.Rpcs> as Request['_tag']]: (payload: Rpc.Payload<Request>) => Effect.Effect<Rpc.Success<Request>, Error>;
        }>,
        Error
    >
>('@rasm/automation-tools/handle/interface-index/Source', { defaultValue: () => () => Effect.succeedNone });

// --- [MODELS] --------------------------------------------------------------------------

class InterfaceIndex extends Data.Class<{
    readonly instance: Instance['instance'];
    readonly tree: typeof Element.InterfaceTree.Type;
    readonly map: InterfaceMap;
    readonly snapshots: HashMap.HashMap<typeof Element.Ref.Type, { readonly sequence: number; readonly whole: boolean }>;
    readonly unvisited: HashMap.HashMap<typeof Element.Ref.Type, { readonly node: Extract<Node, { readonly live: true }>; readonly gone: Option.Option<readonly string[]> }>;
    readonly routes: HashMap.HashMap<typeof Element.Ref.Type, typeof InterfaceDescription.LocatorPath.Type>;
}> {
    static readonly Last = Last;
    static readonly Source = Source;
    static readonly get = (read: InterfaceIndex, ref: typeof Element.Ref.Type) => HashMap.get(walk(read).byRef, ref);
    static readonly locate = (read: InterfaceIndex, locator: string): readonly Node[] => Option.getOrElse(Record.get(walk(read).located, locator), () => Option.toArray(Record.get(remember(read).located, locator)));
    static readonly list = (read: InterfaceIndex) => walk(read).nodes;
    static readonly recall = (read: InterfaceIndex, within?: string): readonly Node[] => (within === undefined ? remember(read).nodes : Option.getOrElse(Record.get(remember(read).under, within), Array.empty<Node>));
    static readonly route = (read: InterfaceIndex, ref: typeof Element.Ref.Type) => HashMap.get(read.routes, ref);
    static readonly narrow = (read: InterfaceIndex, elements: readonly Element[]) => new InterfaceIndex({ ...read, tree: { ...read.tree, elements }, unvisited: HashMap.empty() });
    static readonly intern = (instance: Instance['instance'], node: Node) =>
        node.live ? Effect.succeed(node.element.ref) : AutomationClient.use((server) => server.intern({ instance, locators: [node.element.locator] })).pipe(Effect.flatMap((refs) => Effect.fromOption(Array.head(refs), () => AutomationToolsError.of({ _tag: 'NotInterned' }, node.element.locator))));
    static readonly find = (read: InterfaceIndex, { query, kind, among = [...walk(read).nodes, ...remember(read).nodes] }: { readonly query: string; readonly kind: Option.Option<(typeof Element.cases.control.Type)['kind']>; readonly among?: readonly Node[] | undefined }) => {
        const { last, descends } = split(query);
        const kept = among.filter((each) => descends(each.above) && (Option.isNone(kind) || (each.element._tag === 'control' && Option.contains(kind, each.element.kind))));
        const ranked = Query.default
            .index(kept, (each) => [
                ...Option.toArray(each.name),
                ...Option.toArray(each.value).flatMap((value) => [value, Predicate.hasProperty(value, 'value') ? value.value : undefined].filter(Predicate.isString)),
                ...Match.value(each).pipe(
                    Match.when({ live: true }, ({ element }) => [...Array.fromNullishOr(element.help), ...(element._tag === 'control' ? (element.labels ?? []) : [])]),
                    Match.when({ element: { _tag: 'control' } }, ({ element }) => [...Option.toArray(element.help), ...Option.getOrElse(element.labels, Array.empty<string>)]),
                    Match.orElse(Array.empty<string>),
                ),
            ])
            .rank(last);
        return Array.sortWith(ranked, ({ live }) => live, Order.flip(Order.Boolean));
    };
    static readonly open = (read: InterfaceIndex, wanted: Node): Result.Result<readonly Node[], AutomationError | SearchError> => {
        const links = Array.reverse(
            Array.unfold({ at: wanted, seen: HashSet.empty<string>() }, ({ at, seen }) =>
                Option.gen(function* () {
                    const shut = yield* Option.filter(holder(at), ({ locator }) => Array.isReadonlyArrayEmpty(show(read, locator)));
                    const { control } = yield* Array.findFirst(shut.openers, (opener) => !HashSet.has(seen, opener.control) && Array.isReadonlyArrayNonEmpty(InterfaceIndex.locate(read, opener.control)));
                    const found = yield* Option.liftPredicate(InterfaceIndex.locate(read, control), Array.isReadonlyArrayNonEmpty);
                    return [found, { at: Array.headNonEmpty(found), seen: HashSet.add(seen, control) }] as const;
                }),
            ),
        );
        const chain = links.map(Array.headNonEmpty);
        const root = Array.headNonEmpty(Array.append(chain, wanted));
        const sits = holder(root);
        const subject = Option.getOrElse(Option.firstSomeOf([wanted.token, wanted.path]), () => (wanted.live ? `${wanted.element.ref}` : wanted.element._tag));
        const alike = (tokens: readonly string[]) => Result.fail(SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: `item reaching ${subject}`, candidates: tokens }));
        const shown = Option.match(sits, { onNone: Array.empty<Container>, onSome: ({ locator }) => show(read, locator) });
        return Match.value({ doubled: Array.findFirst(links, (found) => found.length > 1), reached: root.live || menu(root), shown, sits }).pipe(
            Match.when({ doubled: Option.isSome }, ({ doubled }) => alike(Array.getSomes(doubled.value.map(({ token, path }) => Option.firstSomeOf([token, path]))))),
            Match.when({ reached: true }, () => Result.succeed(chain.filter((_, at) => !Option.exists(Array.get([...chain, wanted], at + 1), menu)))),
            Match.when({ shown: (held: readonly Container[]) => held.length > 1 }, ({ shown: several }) => alike(several.map(({ kind, title, ref }) => caption(kind, Option.flatMap(Option.fromUndefinedOr(title), label), Option.some(ref))))),
            Match.when({ shown: (held: readonly Container[]) => held.some(({ truncated }) => truncated) }, () => Result.succeed([])),
            Match.when({ sits: Option.isSome }, ({ sits: held }) => Result.fail(refuse(read, { subject, locator: held.value.locator, known: caption(held.value.kind, Option.flatMap(held.value.title, label), Option.none()) }))),
            Match.orElse(() => Result.succeed([])),
        );
    };
    static readonly resolve = (read: InterfaceIndex, at: number | string): ReturnType<typeof seek> => {
        const known = Option.flatMap(Option.liftPredicate(at, Predicate.isString), (given) => Option.map(Record.get(remember(read).paths, given), (found) => ({ given, found })));
        return Option.match(known, {
            onNone: () => seek(read, at, Option.none()).pipe(Result.orElse(() => seek(read, at, read.pipe(remember, Option.some)))),
            onSome: ({ given, found }) => {
                const live = walk(read).nodes.filter(({ path }) => Option.exists(path, (title) => Query.default.equivalence(title, given)));
                const reachable = found.live || !Option.contains(found.path, given) || Result.isSuccess(InterfaceIndex.open(read, found)) ? [] : remember(read).nodes.filter((node) => Option.contains(node.path, given) && Result.isSuccess(InterfaceIndex.open(read, node)));
                return Option.match(Option.firstSomeOf([Option.map(Option.liftPredicate(live, Predicate.isTupleOf(1)), ([only]) => only), Option.map(Option.liftPredicate(reachable, Predicate.isTupleOf(1)), ([only]) => only)]), { onNone: () => Result.succeed(found), onSome: Result.succeed });
            },
        });
    };
    static readonly close = (read: InterfaceIndex, { sequence, ref, facts }: { readonly sequence: number; readonly ref: typeof Element.Ref.Type; readonly facts: readonly string[] }) =>
        HashMap.has(walk(read).byRef, ref) || HashMap.has(read.unvisited, ref) ? reconcile(read, { stated: { sequence, elements: [] }, cause: { _tag: 'closed', ref, facts }, map: read.map, routes: HashMap.empty() }) : read;
    static readonly lastOf = (instance: Instance['instance']) =>
        Effect.map(
            Server.Handle.use((handle) => handle.get(Last)),
            Option.filter((read: InterfaceIndex) => read.instance === instance),
        );
    static readonly read = (target: Current, scope: typeof Element.ReadScope.Type = APPLICATION) => Effect.map(scan(target, scope), ({ stated, held }) => (scope._tag === 'application' ? held : InterfaceIndex.narrow(held, stated.elements)));
    static readonly fill = Effect.fnUntraced(function* (target: Current) {
        const held = yield* InterfaceIndex.lastOf(target.live.instance);
        const lists = Option.toArray(held)
            .flatMap((last) => walk(last).nodes.filter(({ element }) => !HashMap.has(last.unvisited, element.ref)))
            .flatMap(({ element }) => (element._tag === 'control' && element.kind === 'collection' ? [{ collection: element, count: element.total ?? 0 }] : []))
            .filter(({ collection, count }) => count > rows(collection));
        return yield* Effect.forEach(
            lists,
            Effect.fnUntraced(function* ({ collection, count }) {
                const page = yield* Effect.result(InterfaceIndex.read(target, { _tag: 'rows', ref: collection.ref, from: 0, count: Math.min(count, 200) }));
                const fetched = Result.map(page, (now) => Option.match(InterfaceIndex.get(now, collection.ref), { onNone: () => 0, onSome: ({ element }) => (element._tag === 'control' ? rows(element) : 0) }));
                return { ref: collection.ref, total: count, read: fetched };
            }),
            { concurrency: 4 },
        );
    });
    static readonly reach = Effect.fnUntraced(function* (target: Current, at: number | string) {
        const held = yield* InterfaceIndex.lastOf(target.live.instance);
        const shown = Option.flatMap(held, (last) => Result.getSuccess(InterfaceIndex.resolve(last, at)).pipe(Option.filter(({ live }) => live)));
        const container = Option.flatMap(held, (last) => Option.flatMap(Option.liftPredicate(at, Predicate.isNumber), (ref) => HashMap.get(last.unvisited, ref)).pipe(Option.map(({ node }) => ({ last, ref: Array.lastNonEmpty(node.containers).ref }))));
        const again = Option.match(container, {
            onNone: () => Effect.map(scan(target, APPLICATION), (now) => now.held),
            onSome: ({ last, ref }) =>
                scan(target, { _tag: 'container', ref }).pipe(
                    Effect.map((now) => now.held),
                    Effect.catchIf(
                        (error) => Schema.is(AutomationError)(error) && error.reason._tag === 'NotOpen',
                        () => Effect.succeed(last),
                    ),
                ),
        });
        const tried = yield* Option.match(shown, { onSome: (found) => Effect.succeed(Result.succeed(found)), onNone: () => Effect.map(again, (now) => InterfaceIndex.resolve(now, at)) });
        const pages = yield* Effect.when(InterfaceIndex.fill(target), Effect.succeed(Result.isFailure(tried) && Predicate.isString(at)));
        const filled = Option.filter(yield* Server.Handle.use((handle) => handle.get(Last)), () => Option.exists(pages, Array.isReadonlyArrayNonEmpty));
        return yield* filled.pipe(Option.match({ onNone: () => tried, onSome: (now) => InterfaceIndex.resolve(now, at) }), Effect.fromResult);
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContainer = Element.isAnyOf(['container']);
const label = (text: string | undefined) =>
    Option.fromUndefinedOr(text).pipe(
        Option.map((shown) =>
            shown
                .replaceAll(/\s+/gu, ' ')
                .replace(/\s*[:：]\s*$/u, '')
                .trim(),
        ),
        Option.filter(String.isNonEmpty),
    );
const trace = (above: readonly string[], name: Option.Option<string>) => ({ above, name, path: Option.map(Option.liftPredicate([...above, ...Option.toArray(name)], Array.isReadonlyArrayNonEmpty), Array.join(' > ')) });
const split = (at: string) => {
    const segments = String.split(at, '>').map(String.trim).filter(String.isNonEmpty);
    const tests = Array.dropRight(segments, 1).map((segment) => Query.default.containsWords(segment));
    return {
        last: Option.getOrElse(Array.last(segments), () => ''),
        descends: (above: readonly string[]) => Array.isReadonlyArrayEmpty(above.reduce((left, held) => (Option.exists(Array.head(left), (test) => test(held)) ? Array.drop(left, 1) : left), tests)),
    };
};
const flatten = (elements: readonly Element[], above: readonly string[], containers: readonly Container[]): readonly Extract<Node, { readonly live: true }>[] =>
    elements.flatMap((element) => {
        const { named, value } = Element.match(element, {
            container: (held): { readonly named: string | undefined; readonly value: Node['value'] } => ({ named: held.title, value: Option.none() }),
            control: (held) => (held.kind === 'label' && Predicate.isTagged(held.value, 'text') ? { named: held.value.value, value: Option.none() } : { named: held.label?.text, value: Option.fromUndefinedOr(held.value) }),
            option: (held) => ({ named: held.label, value: Option.none() }),
        });
        const traced = trace(element._tag === 'control' ? [...above, ...Array.fromNullishOr(element.section)] : above, label(named));
        const within = isContainer(element) ? [...containers, element] : containers;
        const below = flatten(element.children, [...traced.above, ...Option.toArray(traced.name)], within);
        return Array.isReadonlyArrayNonEmpty(within) ? [{ ...traced, live: true as const, element, containers: within, token: Option.none(), value }, ...below] : below;
    });
const walk = Function.memoize((read: InterfaceIndex) => {
    const shown = flatten(read.tree.elements, [], []);
    const carried = HashMap.toValues(read.unvisited).flatMap(({ node, gone }) => (Option.isNone(gone) ? [node] : []));
    const pairs = [...carried, ...shown].map((node) => [node.element.ref, node] as const);
    const refs = new Set(pairs.map(([ref]) => ref));
    const unread = shown.flatMap((node) => (node.element._tag === 'control' && node.element.opens !== undefined && !refs.has(node.element.opens) ? [[node.element.opens, node] as const] : []));
    const placed = [...shown, ...carried].flatMap((node) => (node.element._tag === 'option' ? [] : [{ at: node.element.locator, node }]));
    return { nodes: [...shown, ...carried], byRef: HashMap.fromIterable([...unread, ...pairs]), located: Record.map(Array.groupBy(placed, Struct.get('at')), Array.map(Struct.get('node'))) };
});
const lineage = (controls: Stored['controls'], at: Option.Option<string>, seen: HashSet.HashSet<string>): readonly string[] =>
    Option.gen(function* () {
        const held = yield* Option.filter(at, (locator) => !HashSet.has(seen, locator));
        const control = yield* Record.get(controls, held);
        return [...lineage(controls, control.parent, HashSet.add(seen, held)), ...Option.toArray(control.section), ...control.label.pipe(Option.map(Struct.get('text')), Option.flatMap(label), Option.toArray)];
    }).pipe(Option.getOrElse(Array.empty<string>));
const remember = Function.memoize((read: InterfaceIndex) => {
    const { containers } = read.map;
    const { located } = walk(read);
    const lead = (locator: string, seen: HashSet.HashSet<string>): readonly string[] =>
        Option.gen(function* () {
            const { container } = yield* Record.get(containers, locator);
            const openers = Array.sortWith(container.openers, ({ stats }) => stats.first, DateTime.Order);
            const from = yield* Array.findFirst(openers, (opener) => !HashSet.has(seen, opener.container));
            const held = yield* Record.get(containers, from.container);
            return [...lead(from.container, HashSet.add(seen, from.container)), ...held.container.title.pipe(Option.flatMap(label), Option.toArray), ...lineage(held.controls, Option.some(from.control), HashSet.empty())];
        }).pipe(Option.getOrElse(Array.empty<string>));
    const listed = Array.sortWith(Record.toEntries(containers), ([, entry]) => entry.container.stats.first, DateTime.Order).flatMap(([locator, entry]): readonly Extract<Node, { readonly live: false }>[] => {
        const container = { ...entry.container, _tag: 'container' as const, locator };
        const led = lead(locator, HashSet.make(locator));
        const title = Option.flatMap(entry.container.title, label).pipe(Option.orElse(() => (Array.isReadonlyArrayEmpty(led) ? Option.some<string>(entry.container.kind) : Option.none())));
        const traced = trace(led, title);
        const controls = Array.sortWith(Record.toEntries(entry.controls), ([, control]) => control.stats.first, DateTime.Order).filter(([, control]) => Option.isNone(control.retired));
        return [
            { ...traced, live: false, element: container, containers: [container], token: traced.path, value: Option.none() },
            ...controls.map(([at, control]) => {
                const named = trace([...traced.above, ...Option.toArray(title), ...lineage(entry.controls, control.parent, HashSet.make(at)), ...Option.toArray(control.section)], control.label.pipe(Option.map(Struct.get('text')), Option.flatMap(label)));
                return { ...named, live: false as const, element: { ...control, _tag: 'control' as const, locator: at }, containers: [container] as const, token: Option.zipRight(named.name, named.path), value: control.value };
            }),
        ];
    });
    const [, counted] = Array.mapAccum(listed, HashMap.empty<string, number>(), (counts, each) => {
        const count = Option.match(each.token, { onNone: () => 1, onSome: (plain) => HashMap.get(counts, plain).pipe(Option.getOrElse(() => 0)) + 1 });
        return [Option.match(each.token, { onNone: () => counts, onSome: (plain) => HashMap.set(counts, plain, count) }), count === 1 ? each : { ...each, token: Option.map(each.token, (plain) => `${plain} #${count}`) }] as const;
    });
    const [aliases, nodes] = Array.partition(counted, (each) => Option.match(Record.get(located, each.element.locator), { onNone: () => Result.fail(each), onSome: (found) => Result.succeed(Option.all({ at: each.token, to: Option.liftPredicate(found, Predicate.isTupleOf(1)) })) }));
    return {
        nodes,
        paths: Record.fromEntries<readonly [string, Node]>([...Array.getSomes(aliases).map(({ at, to }) => [at, to[0]] as const), ...nodes.flatMap((each) => Option.toArray(each.token).map((at) => [at, each] as const))]),
        located: Record.fromIterableBy(nodes, ({ element }) => element.locator),
        under: Array.groupBy(
            nodes.filter(({ element }) => element._tag === 'control'),
            ({ containers: within }) => Array.headNonEmpty(within).locator,
        ),
    };
});
const caption = (kind: Container['kind'], title: Option.Option<string>, ref: Option.Option<number>) => [kind, ...Option.toArray(title), ...Option.toArray(ref).map((held) => `${held}`)].join(' ');
const show = (read: InterfaceIndex, locator: string) =>
    Option.toArray(Record.get(walk(read).located, locator))
        .flat()
        .flatMap(({ element }) => (isContainer(element) ? [element] : []));
const refuse = (read: InterfaceIndex, { subject, locator, known }: { readonly subject: string; readonly locator: string; readonly known: string }) => {
    const open = show(read, locator);
    const shut = HashMap.toValues(read.unvisited).flatMap(({ node, gone }) => (Option.isSome(gone) && isContainer(node.element) && node.element.locator === locator ? [[caption(node.element.kind, label(node.element.title), Option.some(node.element.ref)), ...gone.value]] : []));
    const values = Array.match(open, { onEmpty: () => Option.getOrElse(Array.head(shut), () => [known]), onNonEmpty: (held) => held.map(({ kind, title, ref }) => caption(kind, label(title), Option.some(ref))) });
    return AutomationError.of({ _tag: Array.isReadonlyArrayEmpty(open) ? 'NotOpen' : 'Absent' }, subject, { values });
};
const seek = (read: InterfaceIndex, at: number | string, recalled: Option.Option<ReturnType<typeof remember>>): Result.Result<Node, AutomationError | SearchError> => {
    const { nodes, byRef, located } = walk(read);
    const miss = (subject: string, candidates: readonly Node[], reason?: typeof SearchError.fields.reason.Type) =>
        Result.fail(SearchError.of({ reason: reason ?? { _tag: 'Missing' }, subject, query: Option.some(`${at}`), candidates: candidates.flatMap((node) => (node.live ? [[node.element.ref, ...Option.toArray(node.path)].join(' ')] : Option.toArray(node.token))) }));
    return Option.match(Option.liftPredicate(at, Predicate.isNumber), {
        onSome: (ref) => {
            const held = HashMap.get(byRef, ref);
            const lapsed = HashMap.get(read.unvisited, ref).pipe(Option.filter(({ gone }) => Option.isSome(gone)));
            const again: readonly Node[] = pipe(
                Option.flatMap(lapsed, ({ node }) => Option.liftPredicate(node.element, Element.isAnyOf(['container', 'control']))),
                Option.match({ onNone: Array.empty<Node>, onSome: ({ locator }) => [...Option.toArray(Record.get(located, locator)).flat(), ...Option.flatMap(recalled, (map) => Record.get(map.located, locator)).pipe(Option.toArray)] }),
            );
            return Match.value({ held, lapsed }).pipe(
                Match.when({ held: Option.isSome }, ({ held: found }) => Result.succeed(found.value)),
                Match.when({ lapsed: Option.isSome }, ({ lapsed: lost }) => {
                    const container = Array.lastNonEmpty(lost.value.node.containers);
                    return Result.fromOption(Array.head(again), () => refuse(read, { subject: `${ref}`, locator: container.locator, known: caption(container.kind, label(container.title), Option.some(container.ref)) }));
                }),
                Match.orElse(() => miss('reference', [])),
            );
        },
        onNone: () => {
            const { last, descends } = split(`${at}`);
            const pools: readonly (readonly Node[])[] = [nodes, ...Option.toArray(recalled).map((map) => map.nodes)];
            const tiers = Array.cartesian(pools, [(name: string) => Query.default.equivalence(name, last), Query.default.containsWords(last)]);
            const found = Array.findFirst(tiers, ([pool, test]) =>
                Option.liftPredicate(
                    pool.filter((each) => Option.exists(each.name, test) && descends(each.above)),
                    Array.isReadonlyArrayNonEmpty,
                ),
            );
            const sectioned = nodes.flatMap((each) => (each.element._tag === 'control' && each.element.section !== undefined && Query.default.equivalence(each.element.section, last) && descends(Array.dropRight(each.above, 1)) ? byRef.pipe(HashMap.get(Array.lastNonEmpty(each.containers).ref), Option.toArray) : []));
            const candidates = Option.getOrElse(found, (): readonly Node[] => [...new Set(sectioned)]);
            return Array.match(candidates, {
                onEmpty: () => miss('control, option, or container', Query.default.index(pools.flat(), ({ name }) => Option.toArray(name)).rank(last)),
                onNonEmpty: (several) => (Predicate.isTupleOf(several, 1) ? Result.succeed(several[0]) : miss('control, option, or container', several, { _tag: 'Ambiguous' })),
            });
        },
    });
};
const holder = (node: Node) => (node.live ? Option.none() : Option.some(Array.lastNonEmpty(node.containers)));
const menu = ({ containers }: Node) => containers.at(-1)?.kind === 'menu';
const reconcile = (
    before: InterfaceIndex,
    { stated, cause, map, routes }: { readonly stated: typeof Element.InterfaceTree.Type; readonly cause: typeof Element.ReadScope.Type | { readonly _tag: 'closed'; readonly ref: typeof Element.Ref.Type; readonly facts: readonly string[] }; readonly map: InterfaceMap; readonly routes: InterfaceIndex['routes'] },
): InterfaceIndex => {
    const { nodes, byRef } = walk(before);
    const [whole, facts, said] = [cause._tag === 'application', cause._tag === 'closed' ? cause.facts : [], flatten(stated.elements, [], [])];
    const newer = (ref: number) => HashMap.get(before.snapshots, ref).pipe(Option.exists(({ sequence }) => sequence > stated.sequence));
    const fresh = HashMap.fromIterable(said.flatMap(({ element }) => (isContainer(element) && !newer(element.ref) ? [[element.ref, element] as const] : [])));
    const held = (ref: number) => HashMap.get(byRef, ref).pipe(Option.flatMap(({ element }) => (isContainer(element) && element.ref === ref ? Option.some(element) : Option.none())));
    const gone = ({ ref }: Container) => !HashMap.has(fresh, ref) && !newer(ref) && (cause._tag === 'closed' ? ref === cause.ref : whole && HashMap.get(before.snapshots, ref).pipe(Option.exists((read) => read.whole)));
    const host = cause._tag === 'menu' ? HashMap.get(byRef, cause.ref).pipe(Option.map(({ containers }) => Array.lastNonEmpty(containers).ref)) : Option.none<number>();
    const [top, rooted] = [new Set(before.tree.elements.map((root) => root.ref)), stated.elements.filter(isContainer).filter(({ ref }) => HashMap.has(fresh, ref))];
    const roots = new Set(rooted.map(({ ref }) => ref));
    const adopt = (ref: number) => (Option.contains(host, ref) ? rooted.filter((root) => Option.isNone(held(root.ref))).map(graft) : []);
    const graft = (version: Container): Container => ({
        ...version,
        children: [...version.children.filter((child) => !isContainer(child) || HashMap.has(fresh, child.ref)).map((child) => (isContainer(child) ? graft(child) : child)), ...Option.match(held(version.ref), { onNone: Array.empty<Element>, onSome: ({ children }) => sift(children) }), ...adopt(version.ref)],
    });
    const sift = (elements: readonly Element[]): readonly Element[] =>
        elements.filter(isContainer).flatMap((kept) =>
            fresh.pipe(
                HashMap.get(kept.ref),
                Option.match({
                    onSome: (version) => (roots.has(version.ref) && !top.has(version.ref) ? [graft(version)] : []),
                    onNone: () => (gone(kept) ? sift(kept.children) : [{ ...kept, children: [...kept.children.filter(Predicate.not(isContainer)), ...sift(kept.children), ...adopt(kept.ref)] }]),
                }),
            ),
        );
    const raised = rooted.filter(({ ref }) => top.has(ref) || (Option.isNone(host) && Option.isNone(held(ref))));
    const owned = (listed: typeof said) =>
        Map.groupBy(
            listed.filter(({ element }) => !isContainer(element)),
            ({ containers }) => Array.lastNonEmpty(containers).ref,
        );
    const [now, was] = [owned(said), owned(nodes)];
    const versions = HashMap.toValues(fresh).map((version) => {
        const listed = (now.get(version.ref) ?? []).map(({ element }) => element);
        const refs = new Set(listed.map(({ ref }) => ref));
        const unlisted = listed.reduce((count, each) => count + (each._tag === 'control' && each.kind === 'collection' ? (each.total ?? 0) : 0) - (each._tag === 'control' && each.kind === 'row' ? 1 : 0), 0);
        return { version, short: version.truncated || unlisted > 0, lacking: (was.get(version.ref) ?? []).filter(({ element }) => !refs.has(element.ref)) };
    });
    const dropped = nodes.filter(({ containers }) => gone(Array.lastNonEmpty(containers)));
    const complete = new Set(versions.flatMap(({ version, short }) => (short ? [] : [version.locator])));
    const present = new Set(said.map(({ element }) => element.ref));
    const pointer = whole && stated.sequence >= before.tree.sequence ? stated.pointer : before.tree.pointer;
    const marks = [...HashMap.keys(fresh), ...dropped.flatMap(({ element }) => (isContainer(element) ? [element.ref] : []))].map((ref) => [ref, { sequence: stated.sequence, whole: whole || HashMap.get(before.snapshots, ref).pipe(Option.exists((read) => read.whole)) }] as const);
    return new InterfaceIndex({
        instance: before.instance,
        tree: { sequence: Math.max(before.tree.sequence, stated.sequence), elements: [...raised.map(graft), ...sift(before.tree.elements)], ...(pointer === undefined ? {} : { pointer }) },
        map,
        snapshots: HashMap.setMany(before.snapshots, marks),
        unvisited: pipe(
            before.unvisited,
            HashMap.filter(({ node, gone: lost }) => Option.isNone(lost) || !complete.has(Array.lastNonEmpty(node.containers).locator)),
            HashMap.map((lost) => (cause._tag === 'closed' && Option.isSome(lost.gone) && Array.lastNonEmpty(lost.node.containers).ref === cause.ref ? { ...lost, gone: Option.some(facts) } : lost)),
            HashMap.setMany(versions.flatMap(({ short, lacking }) => lacking.map((node) => [node.element.ref, { node, gone: short ? Option.none<readonly string[]>() : Option.some<readonly string[]>([]) }] as const))),
            HashMap.setMany(dropped.map((node) => [node.element.ref, { node, gone: Option.some(facts) }] as const)),
            HashMap.filter((_, ref) => !present.has(ref)),
        ),
        routes: HashMap.union(before.routes, routes),
    });
};
const scan = Effect.fnUntraced(function* ({ row, live }: Current, scope: typeof Element.ReadScope.Type) {
    const [server, maps, handle, source] = yield* Effect.all([AutomationClient, InterfaceMap.Store, Server.Handle, Source]);
    const [map, last, client] = yield* Effect.all([maps.use(live, Struct.get('present')), InterfaceIndex.lastOf(live.instance), source(row)], { concurrency: 'unbounded' });
    const whole = scope._tag === 'application';
    const within = Option.flatMap(Option.liftPredicate(scope, Element.ReadScope.isAnyOf(['container', 'menu', 'rows'])), ({ ref }) => Option.flatMap(last, (held) => InterfaceIndex.route(held, ref)));
    const linked = Option.filter(client, () => whole || Option.isSome(within));
    const scopes: readonly (typeof Element.ReadScope.Type)[] = [...(whole || Option.isNone(linked) ? [scope] : []), ...(whole ? [{ _tag: 'menus' as const }] : [])];
    const known = Option.match(map.known, { onNone: () => ({}), onSome: (verified) => ({ known: verified }) });
    const trees = yield* Effect.forEach(scopes, (each) => server.interface({ instance: live.instance, scope: each, ...(each._tag === 'application' ? known : {}) }), { concurrency: 'unbounded' });
    const accessible = Option.getOrElse(Array.head(trees), (): typeof Element.InterfaceTree.Type => ({ sequence: Option.match(last, { onNone: () => 0, onSome: (held) => held.tree.sequence }), elements: [] }));
    const described = yield* Option.map(linked, (from) => from.describe(Option.match(within, { onNone: () => ({}), onSome: (at) => ({ within: at }) }))).pipe(Effect.transposeOption);
    const { model, routes } = yield* Option.match(described, {
        onNone: () => Effect.succeed({ model: accessible, routes: HashMap.empty<typeof Element.Ref.Type, typeof InterfaceDescription.LocatorPath.Type>() }),
        onSome: (hosted) =>
            Effect.flatMap(
                maps.use(live, ({ learn }) => learn(hosted)),
                (learned) => InterfaceDescription.compose(accessible, learned, (locators) => server.intern({ instance: live.instance, locators })),
            ),
    });
    yield* Effect.when(
        maps.use(live, ({ observePointer }) => observePointer(model.pointer)),
        Effect.succeed(whole),
    );
    const menus = Array.drop(trees, 1).flatMap(Struct.get('elements'));
    const stated = { ...model, elements: Array.unionWith(model.elements, menus, (left, right) => left.ref === right.ref) };
    const held = yield* handle.modify(Last, (state) => {
        const merged = reconcile(Option.filter(state, (prior) => prior.instance === live.instance).pipe(Option.getOrElse(() => new InterfaceIndex({ instance: live.instance, tree: { sequence: 0, elements: [] }, map, snapshots: HashMap.empty(), unvisited: HashMap.empty(), routes: HashMap.empty() }))), {
            stated,
            cause: scope,
            map,
            routes,
        });
        return [merged, Option.some(merged)] as const;
    });
    return { stated, held };
});
const rows = (collection: Extract<Element, { readonly _tag: 'control' }>) => collection.children.filter((child) => child._tag === 'control' && child.kind === 'row').length;

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceIndex };
