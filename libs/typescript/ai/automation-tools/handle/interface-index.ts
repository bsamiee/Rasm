import type { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceDescription } from '@rasm/macos-automation/interface/description';
import { Element } from '@rasm/macos-automation/interface/element';
import { InterfaceMap } from '@rasm/macos-automation/interface/map.node';
import { Server } from '@rasm/mcp/server';
import { SearchError } from '@rasm/search/errors';
import { Query } from '@rasm/search/query';
import { Array, Context, Data, DateTime, Effect, Filter, flow, Function, HashMap, HashSet, Match, Number, Option, Order, pipe, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import type { Rpc, RpcGroup } from 'effect/rpc';
import { AutomationToolsError } from '#/errors';
import type { Target } from '#/target';

// --- [TYPES] ---------------------------------------------------------------------------

type Current = Effect.Success<typeof Target.current>;
type Container = typeof Element.cases.container.Type;
type Stored = typeof InterfaceMap.Entry.Type;
type Remembered = { readonly locator: typeof Element.Locator.Type } & (({ readonly _tag: 'container' } & Stored['container']) | ({ readonly _tag: 'control' } & Stored['controls'][string]));
type Aimed = Data.TaggedEnum<{ Found: { readonly node: Node }; Unread: { readonly ref: typeof Element.Ref.Type } }>;
type Node = ReturnType<typeof trace> & { readonly token: Option.Option<string> } & (
        | { readonly live: true; readonly element: Element; readonly containers: Array.NonEmptyReadonlyArray<Container>; readonly value: Option.Option<typeof Element.AttributeValue.Type> }
        | { readonly live: false; readonly element: Remembered; readonly containers: Array.NonEmptyReadonlyArray<Extract<Remembered, { readonly _tag: 'container' }> & { readonly trail: readonly string[] }>; readonly value: Option.Option<typeof Element.Value.Type> }
    );

// --- [CONSTANTS] -----------------------------------------------------------------------

const APPLICATION = Element.ReadScope.cases.application.make({});
const ContainerKind = Element.cases.container.fields.kind;
const WORD = /[\p{L}\p{Nd}]/v;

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

const Aimed = Data.taggedEnum<Aimed>();
class InterfaceIndex extends Data.Class<{
    readonly instance: Instance['instance'];
    readonly tree: typeof Element.InterfaceTree.Type;
    readonly map: InterfaceMap;
    readonly snapshots: HashMap.HashMap<typeof Element.Ref.Type, { readonly sequence: number; readonly whole: boolean }>;
    readonly unvisited: HashMap.HashMap<typeof Element.Ref.Type, { readonly node: Extract<Node, { readonly live: true }>; readonly gone: Option.Option<readonly string[]> }>;
    readonly routes: HashMap.HashMap<typeof Element.Ref.Type, typeof InterfaceDescription.LocatorPath.Type>;
    readonly filled: HashMap.HashMap<typeof Element.Ref.Type, number>;
    readonly interned?: HashMap.HashMap<typeof Element.Ref.Type, string>;
}> {
    static readonly Last = Last;
    static readonly Source = Source;
    static readonly Kinds = { menu: Schema.is(ContainerKind.pick(['menu'])), menus: Schema.is(ContainerKind.pick(['menuBar', 'menu'])), transient: Schema.is(ContainerKind.pick(['menuBar', 'menu', 'statusItem'])), statusItem: Schema.is(ContainerKind.pick(['statusItem'])) };
    static readonly isMenuOpener = (node: Node): node is Extract<Node, { readonly live: true }> & { readonly element: Extract<Element, { readonly _tag: 'control' }> } =>
        node.live && node.element._tag === 'control' && ((node.element.kind !== 'choice' && node.element.opens !== undefined) || (node.element.opensPopup === true && InterfaceIndex.Kinds.menus(Array.lastNonEmpty(node.containers).kind)));
    static readonly isOpen = (read: InterfaceIndex, ref: typeof Element.Ref.Type) => Option.exists(InterfaceIndex.get(read, ref), ({ element }) => element.ref === ref);
    static readonly get = (read: InterfaceIndex, ref: typeof Element.Ref.Type) => HashMap.get(walk(read).byRef, ref);
    static readonly locate = (read: InterfaceIndex, locator: string): readonly Node[] => Option.getOrElse(Record.get(walk(read).located, locator), () => Option.toArray(Record.get(remember(read).located, locator)));
    static readonly list = (read: InterfaceIndex) => walk(read).nodes;
    static readonly recall = (read: InterfaceIndex, within?: string): readonly Node[] => UndefinedOr.match(within, { onUndefined: () => remember(read).nodes, onDefined: (at) => Option.getOrElse(Record.get(remember(read).under, at), Array.empty<Node>) });
    static readonly route = (read: InterfaceIndex, ref: typeof Element.Ref.Type) => HashMap.get(read.routes, ref);
    static readonly region = (read: InterfaceIndex, at: number | readonly [number, number, ...number[]], windows: readonly number[]) => {
        const regions = walk(read).nodes.flatMap(({ element, containers }) =>
            Option.gen(function* () {
                const control = yield* Option.filter(Option.liftPredicate(element, Element.isAnyOf(['control'])), ({ kind }) => kind === 'region');
                const frame = yield* Option.fromUndefinedOr(control.frame);
                const window = containers.findLast((each) => each.window !== undefined)?.window;
                const eligible = !HashMap.has(read.unvisited, element.ref) && (windows.length === 0 || (window !== undefined && windows.includes(window)));
                const [[left, top], [width, height]] = frame;
                const matches = Predicate.isNumber(at) ? element.ref === at : at[0] >= left && at[0] < left + width && at[1] >= top && at[1] < top + height;
                const locator = yield* eligible && matches && width > 0 && height > 0 ? InterfaceIndex.route(read, element.ref) : Option.none();
                return { locator, center: [left + width / 2, top + height / 2] as const, window };
            }).pipe(Option.toArray),
        );
        return Option.liftPredicate(regions, Predicate.isTupleOf(1)).pipe(Option.map(Array.headNonEmpty));
    };
    static readonly narrow = (read: InterfaceIndex, elements: readonly Element[]) => new InterfaceIndex({ ...read, tree: { ...read.tree, elements }, unvisited: HashMap.empty() });
    static readonly intern = Effect.fnUntraced(function* (instance: Instance['instance'], nodes: Array.NonEmptyReadonlyArray<Node>) {
        const recalled = Array.dedupe(Array.filterMap(nodes, (node) => (node.live ? Result.failVoid : Result.succeed(node.element.locator))));
        const refs = yield* Array.match(recalled, { onEmpty: () => Effect.succeed(Array.empty<typeof Element.Ref.Type>()), onNonEmpty: (locators) => AutomationClient.use((server) => server.intern({ instance, locators })) });
        const placed = HashMap.fromIterable(Array.zip(recalled, refs));
        const resolved = yield* Effect.forEach(nodes, (node) =>
            node.live
                ? Effect.succeed(node.element.ref)
                : Effect.fromOption(HashMap.get(placed, node.element.locator), () =>
                      AutomationToolsError.of(
                          { _tag: 'NotInterned' },
                          Option.getOrElse(Option.firstSomeOf([node.token, node.path]), () => node.element.kind),
                      ),
                  ),
        );
        yield* Array.isReadonlyArrayEmpty(refs)
            ? Effect.void
            : Server.Handle.use((handle) =>
                  handle.update(
                      Last,
                      Option.map((held) => (held.instance === instance ? new InterfaceIndex({ ...held, interned: HashMap.setMany(held.interned ?? HashMap.empty(), Array.zip(refs, recalled)) }) : held)),
                  ),
              );
        return resolved;
    });
    static readonly find = (read: InterfaceIndex, { query, kind, among }: { readonly query: string; readonly kind: Option.Option<(typeof Element.cases.control.Type)['kind']>; readonly among: Option.Option<readonly Node[]> }) => {
        const { last, descends } = split(query);
        const kept = Option.getOrElse(among, () => [...walk(read).nodes, ...remember(read).nodes]).filter((each) => descends(each.above) && (Option.isNone(kind) || (each.element._tag === 'control' && Option.contains(kind, each.element.kind))));
        const texts = (each: Node) => [
            ...Option.toArray(each.name),
            ...Option.toArray<typeof Element.AttributeValue.Type | typeof Element.Value.Type>(each.value)
                .map((value) => (Predicate.hasProperty(value, 'value') ? value.value : value))
                .filter(Predicate.isString),
            ...Match.value(each).pipe(
                Match.when({ live: true }, ({ element }) => [...Array.fromNullishOr(element.help), ...Element.matchOrElse(element, { control: ({ labels = [] }) => labels }, Array.empty<string>)]),
                Match.when({ element: { _tag: 'control' } }, ({ element }) => [...Option.toArray(element.help), ...Option.getOrElse(element.labels, Array.empty<string>)]),
                Match.orElse(Array.empty<string>),
            ),
        ];
        const index = Query.default.index(kept, texts);
        const ranked = index.rank(last);
        const folded = last.toLocaleLowerCase();
        const anchored = new Set(
            index
                .matches(last)
                .filter(({ name, ranges }) => Option.exists(name, (text) => ranges.some(([start]) => !WORD.test(text[start - 1] ?? ''))))
                .map(Struct.get('item')),
        );
        const tiers = [Query.default.containsWords(last), (text: string) => text.toLocaleLowerCase().includes(folded)].map((test) => ranked.filter((each) => texts(each).some(test)));
        const chosen = Option.getOrElse(Array.findFirst(tiers, Array.isReadonlyArrayNonEmpty), () => ranked.filter((each) => anchored.has(each)));
        return Array.sortWith(chosen, ({ live }) => live, Order.flip(Order.Boolean));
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
        const chain = Array.append(links.map(Array.headNonEmpty), wanted);
        const root = Array.headNonEmpty(chain);
        const sits = holder(root);
        const subject = Option.getOrElse(Option.firstSomeOf([wanted.token, wanted.path]), () => Option.liftPredicate(wanted, (each) => each.live).pipe(Option.match({ onNone: () => wanted.element._tag, onSome: ({ element }) => `${element.ref}` })));
        const alike = (tokens: readonly string[]) => Result.fail(SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: `item reaching ${subject}`, candidates: tokens }));
        return Match.value({ doubled: Array.findFirst(links, (found) => found.length > 1), reached: root.live || menu(root), shown: Option.match(sits, { onNone: Array.empty<Container>, onSome: ({ locator }) => show(read, locator) }), sits }).pipe(
            Match.when({ doubled: Option.isSome }, ({ doubled }) => alike(Array.filterMap(doubled.value, ({ token, path }) => Result.fromOption(Option.firstSomeOf([token, path]), Function.constVoid)))),
            Match.when({ reached: true }, () => Result.succeed(Array.filter(Array.window(chain, 2), ([, next]) => !menu(next)).map(Array.headNonEmpty))),
            Match.when({ shown: (held: readonly Container[]) => held.length > 1 }, ({ shown }) => alike(shown.map(({ kind, title, ref }) => caption(kind, label(title), Option.some(ref))))),
            Match.when({ shown: (held: readonly Container[]) => held.some(({ truncated }) => truncated) }, () => Result.succeed([])),
            Match.when({ sits: Option.isSome }, ({ sits: held }) => Result.fail(refuse(read, { subject, locator: held.value.locator, known: caption(held.value.kind, Option.flatMap(held.value.title, label), Option.none()) }))),
            Match.orElse(() => Result.succeed([])),
        );
    };
    static readonly resolve = (read: InterfaceIndex, at: number | string): ReturnType<typeof seek> =>
        Option.flatMap(Option.liftPredicate(at, Predicate.isString), (given) => Option.map(Record.get(remember(read).paths, given), (found) => ({ given, found, lost: !found.live && Option.contains(found.path, given) && Result.isFailure(InterfaceIndex.open(read, found)) }))).pipe(
            Option.match({
                onNone: () => seek(read, at, Option.none()).pipe(Result.orElse((error) => (isSearchError(error) && error.reason._tag === 'Ambiguous' ? Result.fail(error) : seek(read, at, read.pipe(remember, Option.some))))),
                onSome: ({ given, found, lost }) =>
                    Array.match(dedupeMenuContainers(walk(read).nodes.filter(({ path }) => Option.exists(path, (title) => Query.default.equivalence(title, given)))), {
                        onNonEmpty: (matching) => (Predicate.isTupleOf(matching, 1) ? Result.succeed(matching[0]) : seek(read, at, Option.none())),
                        onEmpty: () => {
                            const reachable = lost ? remember(read).nodes.filter((node) => Option.contains(node.path, given) && Result.isSuccess(InterfaceIndex.open(read, node))) : [];
                            return Predicate.isTupleOf(reachable, 1) ? Result.succeed(reachable[0]) : Result.succeed(found);
                        },
                    }),
            }),
        );
    static readonly close = (read: InterfaceIndex, { sequence, ref, facts }: { readonly sequence: number; readonly ref: typeof Element.Ref.Type; readonly facts: readonly string[] }) =>
        HashMap.has(walk(read).byRef, ref) || HashMap.has(read.unvisited, ref) ? reconcile(read, { stated: { sequence, elements: [] }, cause: { _tag: 'closed', ref, facts }, map: read.map, routes: HashMap.empty() }) : read;
    static readonly lastOf = (instance: Instance['instance']) => Server.Handle.use((handle) => handle.get(Last)).pipe(Effect.map(Option.filter((read: InterfaceIndex) => read.instance === instance)));
    static readonly read = (target: Current, scope: typeof Element.ReadScope.Type = APPLICATION) => Effect.map(scan(target, scope), ({ stated, held }) => Element.ReadScope.matchOrElse(scope, { application: () => held }, () => InterfaceIndex.narrow(held, stated.elements)));
    static readonly fill = Effect.fnUntraced(function* (target: Current) {
        const pages = yield* Effect.forEach(
            Option.toArray(yield* InterfaceIndex.lastOf(target.live.instance))
                .flatMap((last) => walk(last).nodes.filter(({ element }) => !HashMap.has(last.unvisited, element.ref) && !HashMap.get(last.filled, element.ref).pipe(Option.exists(Number.isGreaterThanOrEqualTo(last.tree.sequence)))))
                .flatMap(({ element }) => Element.matchOrElse(element, { control: (collection) => Option.toArray(Option.liftPredicate(collection, ({ kind, total = 0 }) => kind === 'collection' && total > rows(collection))) }, Array.empty)),
            Effect.fnUntraced(function* ({ ref, total = 0 }) {
                const page = yield* Effect.result(InterfaceIndex.read(target, { _tag: 'rows', ref, from: 0, count: Number.min(total, 200) }));
                return { ref, total, read: Result.map(page, (now) => Option.match(InterfaceIndex.get(now, ref), { onNone: () => 0, onSome: ({ element }) => Element.matchOrElse(element, { control: rows }, () => 0) })) };
            }),
            { concurrency: 4 },
        );
        yield* Server.Handle.use((handle) =>
            handle.update(
                Last,
                Option.map(
                    (held) =>
                        new InterfaceIndex({
                            ...held,
                            filled: HashMap.setMany(
                                held.filled,
                                pages.filter(({ read }) => Result.isSuccess(read)).map(({ ref }) => [ref, held.tree.sequence] as const),
                            ),
                        }),
                ),
            ),
        );
        return pages;
    });
    static readonly expand = (target: Current, read: InterfaceIndex, at: string) =>
        Effect.reduce(
            Array.dropRight(split(at).segments, 1),
            () => ({ index: read, above: Array.empty<string>() }),
            ({ index, above }, segment) => {
                const openers = walk(index)
                    .nodes.filter(InterfaceIndex.isMenuOpener)
                    .filter((node) => under(above)(node.above));
                return pipe(
                    [(name: string) => Query.default.equivalence(name, segment), Query.default.containsWords(segment)],
                    Array.findFirst((test) =>
                        Option.liftPredicate(
                            openers.filter((each) => Option.exists(each.name, test)),
                            Array.isReadonlyArrayNonEmpty,
                        ),
                    ),
                    Option.map((matched) =>
                        matched.length > 1 && Array.isReadonlyArrayEmpty(above)
                            ? Option.getOrElse(
                                  Option.liftPredicate(
                                      matched.filter((each) => Array.isReadonlyArrayEmpty(each.above)),
                                      Array.isReadonlyArrayNonEmpty,
                                  ),
                                  () => matched,
                              )
                            : matched,
                    ),
                    Option.filter(Predicate.isTupleOf(1)),
                    Option.map(Array.headNonEmpty),
                    Option.filter((opener) => !Option.exists(Option.fromUndefinedOr(opener.element.opens), (opened) => Option.exists(InterfaceIndex.get(index, opened), ({ element }) => element.ref === opened && Array.isReadonlyArrayNonEmpty(element.children) && (element._tag !== 'container' || !element.truncated)))),
                    Option.match({
                        onNone: () => Effect.succeed({ index, above: [...above, segment] }),
                        onSome: (opener) =>
                            scan(target, { _tag: 'menu', ref: opener.element.ref }).pipe(
                                Effect.map(({ held }) => ({ index: held, above: [...above, segment] })),
                                Effect.catchFilter(Filter.reason('AutomationError', 'NotOpen'), () => Effect.succeed({ index, above: [...above, segment] })),
                            ),
                    }),
                );
            },
        ).pipe(Effect.map(Struct.get('index')));
    static readonly reach = Effect.fnUntraced(function* (target: Current, at: number | string) {
        const held = yield* InterfaceIndex.lastOf(target.live.instance);
        const again = Option.flatMap(held, (last) => Option.flatMap(Option.liftPredicate(at, Predicate.isNumber), (ref) => HashMap.get(last.unvisited, ref)).pipe(Option.map(({ node }) => ({ last, ref: Array.lastNonEmpty(node.containers).ref })))).pipe(
            Option.match({
                onNone: () => Effect.map(scan(target, APPLICATION), (now) => now.held),
                onSome: ({ last, ref }) =>
                    scan(target, { _tag: 'container', ref }).pipe(
                        Effect.map((now) => now.held),
                        Effect.catchFilter(Filter.reason('AutomationError', 'NotOpen'), () => Effect.succeed(last)),
                    ),
            }),
        );
        const initial = yield* Option.flatMap(held, (last) =>
            Result.getSuccess(InterfaceIndex.resolve(last, at)).pipe(
                Option.filter(({ live }) => live),
                Option.map((found): { readonly index: InterfaceIndex; readonly resolved: ReturnType<typeof seek> } => ({ index: last, resolved: Result.succeed(found) })),
            ),
        ).pipe(Option.match({ onSome: Effect.succeed, onNone: () => Effect.map(again, (now) => ({ index: now, resolved: InterfaceIndex.resolve(now, at) })) }));
        const path = Predicate.isString(at);
        const expanded = path && Result.match(initial.resolved, { onFailure: Function.constTrue, onSuccess: (node) => !node.live && menu(node) }) ? yield* Effect.map(InterfaceIndex.expand(target, initial.index, at), (now) => Result.orElse(InterfaceIndex.resolve(now, at), () => initial.resolved)) : initial.resolved;
        const pages = yield* path && Result.isFailure(expanded) ? Effect.asSome(InterfaceIndex.fill(target)) : Effect.succeedNone;
        return yield* Effect.fromResult(Option.exists(pages, Array.isReadonlyArrayNonEmpty) ? Option.match(yield* Server.Handle.use((handle) => handle.get(Last)), { onNone: () => expanded, onSome: (now) => InterfaceIndex.resolve(now, at) }) : expanded);
    });
    static readonly aim = (target: Current, at: number | string) => {
        const found = Effect.map(InterfaceIndex.reach(target, at), (node): Aimed => Aimed.Found({ node }));
        return Predicate.isNumber(at) ? Effect.catchIf(found, AutomationError.refuses('Absent'), () => Effect.succeed(Aimed.Unread({ ref: at }))) : found;
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContainer = Element.isAnyOf(['container']);
const isSearchError = Schema.is(SearchError);
const label = flow(Option.fromUndefinedOr<string | undefined>, Option.map(flow(String.replaceAll(/\s+/gv, ' '), String.trim, String.replace(/ ?[:：]$/v, ''))), Option.filter(String.isNonEmpty));
const trace = (above: readonly string[], name: Option.Option<string>) => ({ above, name, path: Option.map(Option.liftPredicate([...above, ...Option.toArray(name)], Array.isReadonlyArrayNonEmpty), Array.join(' > ')) }) as const;
const sameLast = (trail: readonly string[], title: Option.Option<string>) => Option.exists(title, (text) => Option.exists(Array.last(trail), (previous) => Query.default.equivalence(previous, text)));
const dedupeMenuContainers = (matched: readonly Node[]) => {
    const openers = matched.filter(InterfaceIndex.isMenuOpener);
    return Array.isReadonlyArrayEmpty(openers)
        ? matched
        : matched.filter(
              (each) =>
                  !each.live ||
                  each.element._tag !== 'container' ||
                  !InterfaceIndex.Kinds.menu(each.element.kind) ||
                  !openers.some(
                      (opener) =>
                          opener.element.opens === each.element.ref ||
                          (each.containers.length >= 2 && Option.exists(Array.get(each.containers, each.containers.length - 2), ({ ref }) => ref === Array.lastNonEmpty(opener.containers).ref) && Option.exists(opener.name, (opened) => Option.exists(each.name, (title) => Query.default.equivalence(opened, title)))),
                  ),
          );
};
const under = (segments: readonly string[]) => {
    const tests = segments.map((segment) => Query.default.containsWords(segment));
    return (above: readonly string[]) => Array.isReadonlyArrayEmpty(above.reduce((left, held) => Option.filter(Array.head(left), (test) => test(held)).pipe(Option.match({ onNone: () => left, onSome: () => Array.drop(left, 1) })), tests));
};
const split = (at: string) => {
    const segments = String.split(at, '>').map(String.trim).filter(String.isNonEmpty);
    return { segments, last: Option.getOrElse(Array.last(segments), () => ''), descends: under(Array.dropRight(segments, 1)) };
};
const flatten = (elements: readonly Element[], above: readonly string[], containers: readonly Container[]): readonly Extract<Node, { readonly live: true }>[] =>
    elements.flatMap((element) => {
        const { named, value } = Element.match(element, {
            container: (held): { readonly named: string | undefined; readonly value: Option.Option<typeof Element.AttributeValue.Type> } => ({ named: held.title, value: Option.none() }),
            control: (held) =>
                Option.match(held.kind === 'label' ? Option.liftPredicate(held.value, (text) => Predicate.isTagged(text, 'text')) : Option.none(), {
                    onSome: (text) => ({ named: text.value, value: Option.none() }),
                    onNone: () => ({ named: UndefinedOr.map(held.label, Struct.get('text')), value: Option.fromUndefinedOr(held.value) }),
                }),
            option: (held) => ({ named: held.label, value: Option.none() }),
        });
        const traced = trace(Element.matchOrElse(element, { control: ({ section }) => [...above, ...Array.fromNullishOr(section)] }, Function.constant(above)), label(named));
        const within = Element.matchOrElse(element, { container: (held) => [...containers, held] }, Function.constant(containers));
        const below = flatten(element.children, [...traced.above, ...Option.toArray(traced.name)], within);
        return Array.match(within, { onEmpty: () => below, onNonEmpty: (held) => [{ ...traced, live: true as const, element, containers: held, token: Option.none(), value }, ...below] });
    });
const walk = Function.memoize((read: InterfaceIndex) => {
    const shown = flatten(read.tree.elements, [], []);
    const carried = read.unvisited.pipe(
        HashMap.values,
        Array.filterMap(({ node, gone }) => Option.match(gone, { onNone: () => Result.succeed(node), onSome: Result.fail })),
    );
    const nodes = [...shown, ...carried];
    const placed = nodes.flatMap((node) => Element.matchOrElse(node.element, { option: Array.empty }, ({ locator }) => [{ at: locator, node }]));
    return {
        nodes,
        byRef: HashMap.fromIterable([...shown.flatMap((node) => Element.matchOrElse(node.element, { control: ({ opens }) => Array.fromNullishOr(opens).map((ref) => [ref, node] as const) }, Array.empty)), ...[...carried, ...shown].map((node) => [node.element.ref, node] as const)]),
        located: Record.map(Array.groupBy(placed, Struct.get('at')), Array.map(Struct.get('node'))),
    };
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
            const prefix = lead(from.container, HashSet.add(seen, from.container));
            const title = Option.flatMap(held.container.title, label);
            return [...prefix, ...(sameLast(prefix, title) ? [] : Option.toArray(title)), ...lineage(held.controls, Option.some(from.control), HashSet.empty())];
        }).pipe(Option.getOrElse(Array.empty<string>));
    const listed = Array.sortWith(Record.toEntries(containers), ([, entry]) => entry.container.stats.first, DateTime.Order).flatMap(([locator, entry]): readonly Extract<Node, { readonly live: false }>[] => {
        const led = lead(locator, HashSet.make(locator));
        const title = Option.flatMap(entry.container.title, label).pipe(Option.orElse(() => Option.as(Option.liftPredicate(led, Array.isReadonlyArrayEmpty), entry.container.kind)));
        const traced = trace(sameLast(led, title) ? Array.dropRight(led, 1) : led, title);
        const trail = [...traced.above, ...Option.toArray(title)];
        const container = { ...entry.container, _tag: 'container' as const, locator, trail };
        return [
            { ...traced, live: false, element: container, containers: [container], token: traced.path, value: Option.none() },
            ...Array.sortWith(Record.toEntries(Record.filter(entry.controls, (control) => Option.isNone(control.retired))), ([, control]) => control.stats.first, DateTime.Order).map(([at, control]) => {
                const named = trace([...trail, ...lineage(entry.controls, control.parent, HashSet.make(at)), ...Option.toArray(control.section)], control.label.pipe(Option.map(Struct.get('text')), Option.flatMap(label)));
                return { ...named, live: false as const, element: { ...control, _tag: 'control' as const, locator: at }, containers: [container] as const, token: Option.zipRight(named.name, named.path), value: control.value };
            }),
        ];
    });
    const [, counted] = Array.mapAccum(listed, HashMap.empty<string, number>(), (counts, each) =>
        Option.match(each.token, {
            onNone: () => [counts, each] as const,
            onSome: (plain) => HashMap.get(counts, plain).pipe(Option.match({ onNone: () => [HashMap.set(counts, plain, 1), each] as const, onSome: (count) => [HashMap.set(counts, plain, count + 1), { ...each, token: Option.some(`${plain} #${count + 1}`) }] as const })),
        }),
    );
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
const show = (read: InterfaceIndex, locator: string) => Option.match(Record.get(walk(read).located, locator), { onNone: Array.empty<Container>, onSome: (held) => Array.filterMap(held, ({ element }) => Result.liftPredicate(element, isContainer, Function.constVoid)) });
const refuse = (read: InterfaceIndex, { subject, locator, known }: { readonly subject: string; readonly locator: string; readonly known: string }) =>
    Array.match(show(read, locator), {
        onEmpty: () =>
            AutomationError.of({ _tag: 'NotOpen' }, subject, {
                values: read.unvisited.pipe(
                    HashMap.values,
                    Array.findFirst(({ node: { element }, gone }) => Option.map(Option.all({ held: Option.filter(Option.liftPredicate(element, isContainer), (each) => each.locator === locator), facts: gone }), ({ held, facts }) => [caption(held.kind, label(held.title), Option.some(held.ref)), ...facts])),
                    Option.getOrElse(() => [known]),
                ),
            }),
        onNonEmpty: (open) => AutomationError.of({ _tag: 'Absent' }, subject, { values: open.map(({ kind, title, ref }) => caption(kind, label(title), Option.some(ref))) }),
    });
const seek = (read: InterfaceIndex, at: number | string, recalled: Option.Option<ReturnType<typeof remember>>): Result.Result<Node, AutomationError | SearchError> => {
    const { nodes, byRef, located } = walk(read);
    const miss = (candidates: readonly Node[], { subject = 'control, option, or container', ...rest }: Partial<Pick<SearchError, 'subject' | 'reason'>>) =>
        SearchError.of({ ...rest, subject, query: Option.some(`${at}`), candidates: candidates.flatMap((node) => Option.liftPredicate(node, (each) => each.live).pipe(Option.match({ onNone: () => Option.toArray(node.token), onSome: ({ element, path }) => [[element.ref, ...Option.toArray(path)].join(' ')] }))) });
    return Option.match(Option.liftPredicate(at, Predicate.isNumber), {
        onSome: (ref) => {
            const lapsed = HashMap.get(read.unvisited, ref).pipe(Option.flatMap(({ node, gone }) => Option.as(gone, node)));
            const again = Option.flatMap(lapsed, ({ element }) => Option.liftPredicate(element, Element.isAnyOf(['container', 'control']))).pipe(
                Option.flatMap(({ locator }) => Option.map(Record.get(located, locator), Array.headNonEmpty).pipe(Option.orElse(() => Option.flatMap(recalled, (map) => Record.get(map.located, locator))))),
            );
            return HashMap.get(byRef, ref).pipe(
                Option.map(Result.succeed),
                Option.orElse(() => Option.map(lapsed, ({ containers }) => Array.lastNonEmpty(containers)).pipe(Option.map((shut) => Result.fromOption(again, () => refuse(read, { subject: `${ref}`, locator: shut.locator, known: caption(shut.kind, label(shut.title), Option.some(shut.ref)) }))))),
                Option.orElse(() =>
                    Option.fromUndefinedOr(read.interned).pipe(
                        Option.flatMap(HashMap.get(ref)),
                        Option.flatMap((locator) => Array.head(InterfaceIndex.locate(read, locator))),
                        Option.map(Result.succeed),
                    ),
                ),
                Option.getOrElse(() => Result.fail(AutomationError.of({ _tag: 'Absent' }, `reference ${ref}`, { values: ['in no read of this handle'] }))),
            );
        },
        onNone: () => {
            const { last, descends } = split(`${at}`);
            const pools: readonly (readonly Node[])[] = [nodes, ...Option.toArray(recalled).map((map) => map.nodes)];
            return Array.findFirst(Array.cartesian(pools, [(name: string) => Query.default.equivalence(name, last), Query.default.containsWords(last)]), ([pool, test]) =>
                Option.liftPredicate(
                    pool.filter((each) => Option.exists(each.name, test) && descends(each.above)),
                    Array.isReadonlyArrayNonEmpty,
                ),
            ).pipe(
                Option.getOrElse((): readonly Node[] => [
                    ...new Set(
                        nodes.filter(({ element, above }) => element._tag === 'control' && element.section !== undefined && Query.default.equivalence(element.section, last) && descends(Array.dropRight(above, 1))).flatMap(({ containers }) => byRef.pipe(HashMap.get(Array.lastNonEmpty(containers).ref), Option.toArray)),
                    ),
                ]),
                Array.match({
                    onEmpty: () => Result.fail(miss(Query.default.index(pools.flat(), ({ name }) => Option.toArray(name)).rank(last), {})),
                    onNonEmpty: (several) => Result.liftPredicate(dedupeMenuContainers(several), Predicate.isTupleOf(1), (many) => miss(many, { reason: { _tag: 'Ambiguous' } })).pipe(Result.map(([only]) => only)),
                }),
            );
        },
    });
};
const holder = (node: Node) => Option.liftPredicate(node, (each) => !each.live).pipe(Option.map(({ containers }) => Array.lastNonEmpty(containers)));
const menu = ({ containers }: Node) => InterfaceIndex.Kinds.menu(Array.lastNonEmpty<Pick<Container, 'kind'>>(containers).kind);
const reconcile = (
    before: InterfaceIndex,
    { stated, cause, map, routes }: { readonly stated: typeof Element.InterfaceTree.Type; readonly cause: typeof Element.ReadScope.Type | { readonly _tag: 'closed'; readonly ref: typeof Element.Ref.Type; readonly facts: readonly string[] }; readonly map: InterfaceMap; readonly routes: InterfaceIndex['routes'] },
): InterfaceIndex => {
    const { nodes, byRef } = walk(before);
    const whole = cause._tag === 'application';
    const facts = Option.liftPredicate(cause, (each) => each._tag === 'closed').pipe(Option.match({ onNone: Array.empty<string>, onSome: (closed) => closed.facts }));
    const said = flatten(stated.elements, [], []);
    const newer = (ref: number) => HashMap.get(before.snapshots, ref).pipe(Option.exists(({ sequence }) => sequence > stated.sequence));
    const fresh = HashMap.fromIterable(said.flatMap(({ element }) => Element.matchOrElse(element, { container: (held) => (newer(held.ref) ? Array.empty() : [[held.ref, held] as const]) }, Array.empty)));
    const held = (ref: number) => HashMap.get(byRef, ref).pipe(Option.flatMap(({ element }) => Option.filter(Option.liftPredicate(element, isContainer), (version) => version.ref === ref)));
    const gone = ({ ref }: Container) => !HashMap.has(fresh, ref) && !newer(ref) && ((cause._tag === 'closed' && ref === cause.ref) || (whole && HashMap.get(before.snapshots, ref).pipe(Option.exists((read) => read.whole))));
    const host = Option.liftPredicate(cause, (each) => each._tag === 'menu').pipe(Option.flatMap(({ ref }) => HashMap.get(byRef, ref).pipe(Option.map(({ containers }) => Array.lastNonEmpty(containers).ref))));
    const top = new Set(before.tree.elements.map((root) => root.ref));
    const rooted = stated.elements.filter(isContainer).filter(({ ref }) => HashMap.has(fresh, ref));
    const roots = new Set(rooted.map(({ ref }) => ref));
    const adopt = (ref: number) => (Option.contains(host, ref) ? rooted.filter((root) => Option.isNone(held(root.ref))).map(graft) : Array.empty());
    const graft = (version: Container): Container => ({
        ...version,
        children: [...version.children.filter((child) => !isContainer(child) || HashMap.has(fresh, child.ref)).map(Element.matchOrElse({ container: graft }, Function.identity)), ...Option.match(held(version.ref), { onNone: Array.empty<Element>, onSome: ({ children }) => sift(children) }), ...adopt(version.ref)],
    });
    const sift = (elements: readonly Element[]): readonly Element[] =>
        elements
            .filter(isContainer)
            .flatMap((kept) =>
                fresh.pipe(
                    HashMap.get(kept.ref),
                    Option.match({ onSome: (version) => (roots.has(version.ref) && !top.has(version.ref) ? [graft(version)] : Array.empty()), onNone: () => (gone(kept) ? sift(kept.children) : [{ ...kept, children: [...kept.children.filter(Predicate.not(isContainer)), ...sift(kept.children), ...adopt(kept.ref)] }]) }),
                ),
            );
    const owned = (listed: typeof said) =>
        Map.groupBy(
            listed.filter(({ element }) => !isContainer(element)),
            ({ containers }) => Array.lastNonEmpty(containers).ref,
        );
    const now = owned(said);
    const was = owned(nodes);
    const versions = HashMap.toValues(fresh).map((version) => {
        const listed = (now.get(version.ref) ?? []).map(({ element }) => element);
        const refs = new Set(listed.map(({ ref }) => ref));
        const unlisted = listed.reduce((count, each) => count + ((each._tag === 'control' && each.kind === 'collection' && (each.total ?? 0)) || 0) - Number.Number(each._tag === 'control' && each.kind === 'row'), 0);
        return { version, short: version.truncated || unlisted > 0, lacking: (was.get(version.ref) ?? []).filter(({ element }) => !refs.has(element.ref)) };
    });
    const dropped = nodes.filter(({ containers }) => gone(Array.lastNonEmpty(containers)));
    const complete = new Set(versions.filter(({ short }) => !short).map(({ version }) => version.locator));
    const placed = new Set(said.flatMap(({ element }) => Element.matchOrElse(element, { option: Array.empty }, ({ locator }) => [locator])));
    const present = new Set(said.map(({ element }) => element.ref));
    const current = whole && stated.sequence >= before.tree.sequence ? stated : before.tree;
    return new InterfaceIndex({
        instance: before.instance,
        tree: { sequence: Number.max(before.tree.sequence, stated.sequence), elements: [...rooted.filter(({ ref }) => top.has(ref) || (Option.isNone(host) && Option.isNone(held(ref)))).map(graft), ...sift(before.tree.elements)], ...Struct.pick(current, ['pointer']) },
        map,
        snapshots: HashMap.setMany(
            before.snapshots,
            [...HashMap.keys(fresh), ...dropped.flatMap(({ element }) => Element.matchOrElse(element, { container: ({ ref }) => [ref] }, Array.empty))].map((ref) => [ref, { sequence: stated.sequence, whole: whole || HashMap.get(before.snapshots, ref).pipe(Option.exists((read) => read.whole)) }] as const),
        ),
        unvisited: pipe(
            before.unvisited,
            HashMap.filter(({ node, gone: lost }) => Option.isNone(lost) || !complete.has(Array.lastNonEmpty(node.containers).locator) || Element.matchOrElse(node.element, { option: Function.constFalse }, ({ locator }) => placed.has(locator))),
            HashMap.map((lost) => (cause._tag === 'closed' && Option.isSome(lost.gone) && Array.lastNonEmpty(lost.node.containers).ref === cause.ref ? { ...lost, gone: Option.some(facts) } : lost)),
            HashMap.setMany(versions.flatMap(({ short, lacking }) => lacking.map((node) => [node.element.ref, { node, gone: short ? Option.none<readonly string[]>() : Option.some<readonly string[]>([]) }] as const))),
            HashMap.setMany(dropped.map((node) => [node.element.ref, { node, gone: Option.some(facts) }] as const)),
            HashMap.filter((_, ref) => !present.has(ref)),
        ),
        routes: HashMap.union(before.routes, routes),
        filled: before.filled,
        interned: before.interned ?? HashMap.empty(),
    });
};
const scan = Effect.fnUntraced(function* ({ row, live }: Current, scope: typeof Element.ReadScope.Type) {
    const [server, maps, handle, source] = yield* Effect.all([AutomationClient, InterfaceMap.Store, Server.Handle, Source]);
    const [map, last, client] = yield* Effect.all([maps.use(live, Struct.get('present')), InterfaceIndex.lastOf(live.instance), source(row)], { concurrency: 'unbounded' });
    const whole = scope._tag === 'application';
    const within = Option.flatMap(Option.liftPredicate(scope, Element.ReadScope.isAnyOf(['container', 'menu', 'rows'])), ({ ref }) => Option.flatMap(last, (held) => InterfaceIndex.route(held, ref)));
    const linked = whole || Option.isSome(within) ? client : Option.none();
    const scopes: readonly (typeof Element.ReadScope.Type)[] = Element.ReadScope.matchOrElse(scope, { application: (held) => [held, Element.ReadScope.cases.menus.make({})] }, (held) => Option.match(linked, { onNone: () => [held], onSome: Array.empty }));
    const trees = yield* Effect.forEach(scopes, (each) => server.interface({ instance: live.instance, scope: each, ...Element.ReadScope.matchOrElse(each, { application: () => Record.getSomes({ known: map.known }) }, () => ({})) }), { concurrency: 'unbounded' });
    const accessible = Option.getOrElse(Array.head(trees), (): typeof Element.InterfaceTree.Type => ({ sequence: Option.match(last, { onNone: () => 0, onSome: (held) => held.tree.sequence }), elements: [] }));
    const { model, routes } = yield* Option.match(yield* Option.map(linked, (from) => from.describe(Record.getSomes({ within }))).pipe(Effect.transposeOption), {
        onNone: () => Effect.succeed({ model: accessible, routes: HashMap.empty<typeof Element.Ref.Type, typeof InterfaceDescription.LocatorPath.Type>() }),
        onSome: (hosted) =>
            Effect.flatMap(
                maps.use(live, ({ learn }) => learn(hosted)),
                (learned) => InterfaceDescription.compose(accessible, learned, (locators) => server.intern({ instance: live.instance, locators })),
            ),
    });
    yield* maps.use(live, ({ observePointer }) => observePointer(model.pointer));
    const stated = { ...model, elements: Array.unionWith(model.elements, Array.drop(trees, 1).flatMap(Struct.get('elements')), (left, right) => left.ref === right.ref) };
    return {
        stated,
        held: yield* handle.modify(Last, (state) => {
            const merged = reconcile(
                Option.filter(state, (prior) => prior.instance === live.instance).pipe(
                    Option.getOrElse(() => new InterfaceIndex({ instance: live.instance, tree: { sequence: 0, elements: [] }, map, snapshots: HashMap.empty(), unvisited: HashMap.empty(), routes: HashMap.empty(), filled: HashMap.empty(), interned: HashMap.empty() })),
                ),
                { stated, cause: scope, map, routes },
            );
            return [merged, Option.some(merged)] as const;
        }),
    };
});
const rows = (collection: Extract<Element, { readonly _tag: 'control' }>) => Array.countBy(collection.children, (child) => child._tag === 'control' && child.kind === 'row');

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceIndex };
