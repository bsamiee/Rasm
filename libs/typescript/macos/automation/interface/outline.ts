import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Data, DateTime, flow, Function, HashMap, HashSet, Match, Number, Option, Order, pipe, Predicate, Record, Result, Schema, String, Struct, UndefinedOr } from 'effect';
import type { Instance } from '#/application/instance';
import { AutomationError } from '#/errors';
import type { InterfaceDescription } from '#/interface/description';
import { InterfaceElement } from '#/interface/element';
import { InterfaceMap } from '#/interface/map';
import type { InterfaceTree } from '#/interface/tree';

// --- [VALUES] --------------------------------------------------------------------------

const ContainerKind = InterfaceElement.cases.container.fields.kind;
const WORD = /[\p{L}\p{Nd}]/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Ref = typeof InterfaceElement.Ref.Type;
type Container = typeof InterfaceElement.cases.container.Type;
type Entry = InterfaceMap['containers'][string];
type Remembered = { readonly locator: typeof InterfaceElement.Locator.Type } & (({ readonly _tag: 'container' } & Entry['container']) | ({ readonly _tag: 'control' } & Entry['controls'][string]));
type Node = ReturnType<typeof trace> & { readonly uniquePath: Option.Option<string> } & (
        | { readonly live: true; readonly element: InterfaceElement; readonly containers: Array.NonEmptyReadonlyArray<Container>; readonly value: Option.Option<typeof InterfaceElement.AttributeValue.Type> }
        | { readonly live: false; readonly element: Remembered; readonly containers: Array.NonEmptyReadonlyArray<Extract<Remembered, { readonly _tag: 'container' }> & { readonly trail: readonly string[] }>; readonly value: Option.Option<typeof InterfaceElement.Scalar.Type> }
    );
type Live = Extract<Node, { readonly live: true }>;
type Refusal = AutomationError | SearchError;

class InterfaceOutline extends Data.Class<{
    readonly instance: Instance['instance'];
    readonly tree: InterfaceTree;
    readonly map: InterfaceMap;
    readonly snapshots: HashMap.HashMap<Ref, { readonly sequence: number; readonly whole: boolean }>;
    readonly unvisited: HashMap.HashMap<Ref, { readonly node: Live; readonly gone: Option.Option<readonly string[]> }>;
    readonly sourcePaths: HashMap.HashMap<Ref, typeof InterfaceDescription.LocatorPath.Type>;
    readonly filled: HashMap.HashMap<Ref, number>;
    readonly interned: HashMap.HashMap<Ref, string>;
}> {
    static readonly Kinds = { menus: Schema.is(ContainerKind.pick(['menuBar', 'menu'])), transient: Schema.is(ContainerKind.pick(['menuBar', 'menu', 'statusItem'])) };
    static readonly make = ({ instance, tree = { sequence: 0, elements: [] }, map = InterfaceMap.empty }: { readonly instance: Instance['instance']; readonly tree?: InterfaceTree | undefined; readonly map?: InterfaceMap | undefined }) =>
        new InterfaceOutline({ instance, tree, map, snapshots: HashMap.empty(), unvisited: HashMap.empty(), sourcePaths: HashMap.empty(), filled: HashMap.empty(), interned: HashMap.empty() });
    static readonly isMenuOpener = (node: Node): node is Live & { readonly element: Extract<InterfaceElement, { readonly _tag: 'control' }> } =>
        node.live && node.element._tag === 'control' && ((node.element.kind !== 'choice' && node.element.opens !== undefined) || (node.element.opensPopup === true && InterfaceOutline.Kinds.menus(Array.lastNonEmpty(node.containers).kind)));

    static readonly isUnopenedMenuItem = (node: Node) => !node.live && inMenu(node);
    static readonly rows = (collection: InterfaceElement) => Array.countBy(collection.children, (child) => child._tag === 'control' && child.kind === 'row');
    static readonly segments = (path: string) => String.split(path, '>').map(String.trim).filter(String.isNonEmpty);

    // --- [VIEWS]

    static readonly #shown = Function.memoize(({ tree, unvisited }: InterfaceOutline) => {
        const shown = flatten(tree.elements, [], []);
        const carried = unvisited.pipe(
            HashMap.values,
            Array.filterMap(({ node, gone }) => Option.match(gone, { onNone: () => Result.succeed(node), onSome: Result.fail })),
        );
        const nodes = [...shown, ...carried];
        return {
            nodes,
            byRef: HashMap.fromIterable([...shown.flatMap((node) => InterfaceElement.matchOrElse(node.element, { control: ({ opens }) => Array.fromNullishOr(opens).map((ref) => [ref, node] as const) }, Array.empty)), ...[...carried, ...shown].map((node) => [node.element.ref, node] as const)]),
            located: Record.map(
                Array.groupBy(
                    nodes.flatMap((node) => InterfaceElement.matchOrElse(node.element, { option: Array.empty }, ({ locator }) => [{ at: locator, node }])),
                    Struct.get('at'),
                ),
                Array.map(Struct.get('node')),
            ),
        };
    });
    static readonly #remembered = Function.memoize((read: InterfaceOutline) => {
        const { containers } = read.map;
        const { located } = InterfaceOutline.#shown(read);
        const openerPath = (locator: string, seen: HashSet.HashSet<string>): readonly string[] =>
            Option.gen(function* () {
                const { container } = yield* Record.get(containers, locator);
                const openers = Array.sortWith(container.openers, ({ stats }) => stats.first, DateTime.Order);
                const from = yield* Array.findFirst(openers, (opener) => !HashSet.has(seen, opener.container));
                const held = yield* Record.get(containers, from.container);
                const prefix = openerPath(from.container, HashSet.add(seen, from.container));
                const title = Option.flatMap(held.container.title, label);
                return [...prefix, ...(sameLast(prefix, title) ? [] : Option.toArray(title)), ...lineage(held.controls, Option.some(from.control), HashSet.empty())];
            }).pipe(Option.getOrElse(Array.empty<string>));
        const listed = Array.sortWith(Record.toEntries(containers), ([, entry]) => entry.container.stats.first, DateTime.Order).flatMap(([locator, entry]): readonly Extract<Node, { readonly live: false }>[] => {
            const containerPath = openerPath(locator, HashSet.make(locator));
            const title = Option.flatMap(entry.container.title, label).pipe(Option.orElse(() => Option.as(Option.liftPredicate(containerPath, Array.isReadonlyArrayEmpty), entry.container.kind)));
            const traced = trace(sameLast(containerPath, title) ? Array.dropRight(containerPath, 1) : containerPath, title);
            const trail = [...traced.above, ...Option.toArray(title)];
            const container = { ...entry.container, _tag: 'container' as const, locator, trail };
            return [
                { ...traced, live: false, element: container, containers: [container], uniquePath: traced.path, value: Option.none() },
                ...Array.sortWith(Record.toEntries(Record.filter(entry.controls, (control) => Option.isNone(control.retired))), ([, control]) => control.stats.first, DateTime.Order).map(([at, control]) => {
                    const named = trace([...trail, ...lineage(entry.controls, control.parent, HashSet.make(at)), ...Option.toArray(control.section)], control.label.pipe(Option.map(Struct.get('text')), Option.flatMap(label)));
                    return { ...named, live: false as const, element: { ...control, _tag: 'control' as const, locator: at }, containers: [container] as const, uniquePath: Option.zipRight(named.name, named.path), value: control.value };
                }),
            ];
        });
        const [, counted] = Array.mapAccum(listed, HashMap.empty<string, number>(), (counts, each) =>
            Option.match(each.uniquePath, {
                onNone: () => [counts, each] as const,
                onSome: (plain) => {
                    const count = counts.pipe(HashMap.get(plain), Option.match({ onNone: () => 1, onSome: Number.increment }));
                    return [HashMap.set(counts, plain, count), count === 1 ? each : { ...each, uniquePath: Option.some(`${plain} #${count}`) }] as const;
                },
            }),
        );
        const [aliases, nodes] = Array.partition(counted, (each) => Option.match(Record.get(located, each.element.locator), { onNone: () => Result.fail(each), onSome: (found) => Result.succeed(Option.all({ at: each.uniquePath, to: Option.liftPredicate(found, Predicate.isTupleOf(1)) })) }));
        return {
            nodes,
            paths: Record.fromEntries<readonly [string, Node]>([...Array.getSomes(aliases).map(({ at, to }) => [at, to[0]] as const), ...nodes.flatMap((each) => Option.toArray(each.uniquePath).map((at) => [at, each] as const))]),
            located: Record.fromIterableBy(nodes, ({ element }) => element.locator),
            under: Array.groupBy(
                nodes.filter(({ element }) => element._tag === 'control'),
                ({ containers: within }) => Array.headNonEmpty(within).locator,
            ),
        };
    });

    get nodes() {
        return InterfaceOutline.#shown(this).nodes;
    }

    get(ref: Ref) {
        return HashMap.get(InterfaceOutline.#shown(this).byRef, ref);
    }

    isOpen(ref: Ref) {
        return Option.exists(this.get(ref), ({ element }) => element.ref === ref);
    }

    locate(locator: string): readonly Node[] {
        return Option.getOrElse(Record.get(InterfaceOutline.#shown(this).located, locator), () => Option.toArray(Record.get(InterfaceOutline.#remembered(this).located, locator)));
    }

    recall(within?: string): readonly Node[] {
        const { nodes, under } = InterfaceOutline.#remembered(this);
        return UndefinedOr.match(within, { onUndefined: () => nodes, onDefined: (at) => under[at] ?? [] });
    }

    region(at: Ref | readonly [x: number, y: number, ...rest: number[]], windows: readonly number[]) {
        const regions = this.nodes.flatMap(({ element, containers }) =>
            Option.gen(this, function* () {
                const control = yield* Option.filter(Option.liftPredicate(element, InterfaceElement.isAnyOf(['control'])), ({ kind }) => kind === 'region');
                const [[left, top], [width, height]] = yield* Option.fromUndefinedOr(control.frame);
                const window = containers.findLast((each) => each.window !== undefined)?.window;
                const eligible = !HashMap.has(this.unvisited, element.ref) && (window === undefined || windows.length === 0 || windows.includes(window));
                const matches = Predicate.isNumber(at) ? element.ref === at : at[0] >= left && at[0] < left + width && at[1] >= top && at[1] < top + height;
                const locator = yield* eligible && matches && width > 0 && height > 0 ? HashMap.get(this.sourcePaths, element.ref) : Option.none();
                return { locator, center: [left + width / 2, top + height / 2] as const, window };
            }).pipe(Option.toArray),
        );
        return Option.map(Option.liftPredicate(regions, Predicate.isTupleOf(1)), Array.headNonEmpty);
    }

    unfilled() {
        return this.nodes
            .map(Struct.get('element'))
            .filter(InterfaceElement.isAnyOf(['control']))
            .filter((each) => each.kind === 'collection' && (each.total ?? 0) > InterfaceOutline.rows(each) && !HashMap.has(this.unvisited, each.ref) && !Option.exists(HashMap.get(this.filled, each.ref), Number.isGreaterThanOrEqualTo(this.tree.sequence)));
    }

    unreadOpener(segment: string, above: readonly string[]) {
        const beneath = under(above);
        const openers = this.nodes.filter(InterfaceOutline.isMenuOpener).filter((node) => beneath(node.above));
        return pipe(
            [(name: string) => SearchMatcher.default.equivalence(name, segment), SearchMatcher.default.containsWords(segment)],
            Array.findFirst((test) =>
                Option.liftPredicate(
                    openers.filter((each) => Option.exists(each.name, test)),
                    Array.isReadonlyArrayNonEmpty,
                ),
            ),
            Option.map((matched) => {
                const outermost = matched.filter((each) => Array.isReadonlyArrayEmpty(each.above));
                return matched.length > 1 && Array.isReadonlyArrayEmpty(above) && Array.isReadonlyArrayNonEmpty(outermost) ? outermost : matched;
            }),
            Option.filter(Predicate.isTupleOf(1)),
            Option.map(Array.headNonEmpty),
            Option.filter(({ element: { opens } }) => opens === undefined || !Option.exists(this.get(opens), ({ element }) => element.ref === opens && Array.isReadonlyArrayNonEmpty(element.children) && (element._tag !== 'container' || !element.truncated))),
        );
    }

    // --- [SEARCH]

    find({ query, kind, among }: { readonly query: string; readonly kind: Option.Option<(typeof InterfaceElement.cases.control.Type)['kind']>; readonly among: Option.Option<readonly Node[]> }) {
        const { last, descends } = split(query);
        const kept = Option.getOrElse(among, () => [...this.nodes, ...this.recall()]).filter((each) => descends(each.above) && (Option.isNone(kind) || (each.element._tag === 'control' && Option.contains(kind, each.element.kind))));
        const ranked = rankNodes(kept, last);
        const folded = last.toLocaleLowerCase();
        const holding = [SearchMatcher.default.containsWords(last), (text: string) => text.toLocaleLowerCase().includes(folded)].map((test) => ranked.filter(({ item }) => texts(item).some(test)));
        const chosen = Option.getOrElse(Array.findFirst(holding, Array.isReadonlyArrayNonEmpty), () => ranked.filter(({ item, ranges }) => texts(item).some((text, at) => ranges('text', at).some(([start]) => !WORD.test(text[start - 1] ?? ''))))).map(Struct.get('item'));
        return Array.sortWith(chosen, ({ live }) => live, Order.flip(Order.Boolean));
    }

    openers(wanted: Node): Result.Result<readonly Node[], Refusal> {
        const links = Array.reverse(
            Array.unfold({ at: wanted, seen: HashSet.empty<string>() }, ({ at, seen }) =>
                Option.gen(this, function* () {
                    const shut = yield* Option.filter(holder(at), ({ locator }) => Array.isReadonlyArrayEmpty(this.#open(locator)));
                    const { control } = yield* Array.findFirst(shut.openers, (opener) => !HashSet.has(seen, opener.control) && Array.isReadonlyArrayNonEmpty(this.locate(opener.control)));
                    const found = yield* Option.liftPredicate(this.locate(control), Array.isReadonlyArrayNonEmpty);
                    return [found, { at: Array.headNonEmpty(found), seen: HashSet.add(seen, control) }] as const;
                }),
            ),
        );
        const chain = Array.append(links.map(Array.headNonEmpty), wanted);
        const root = Array.headNonEmpty(chain);
        const wantedContainer = holder(root);
        const subject = Option.getOrElse(nameOf(wanted), () => (wanted.live ? `${wanted.element.ref}` : wanted.element._tag));
        const alike = (candidates: readonly string[]) => Result.fail(SearchError.of({ reason: { _tag: 'Ambiguous' }, subject: `item reaching ${subject}`, candidates }));
        return Match.value({ doubled: Array.findFirst(links, (found) => found.length > 1), reached: root.live || inMenu(root), shown: Option.match(wantedContainer, { onNone: Array.empty<Container>, onSome: ({ locator }) => this.#open(locator) }), wantedContainer }).pipe(
            Match.when({ doubled: Option.isSome }, ({ doubled }) => alike(Array.getSomes(Array.map(doubled.value, (each) => nameOf(each))))),
            Match.when({ reached: true }, () => Result.succeed(Array.filter(Array.window(chain, 2), ([, next]) => !inMenu(next)).map(Array.headNonEmpty))),
            Match.when({ shown: (held: readonly Container[]) => held.length > 1 }, ({ shown }) => alike(shown.map(captionOf))),
            Match.when({ shown: (held: readonly Container[]) => held.some(({ truncated }) => truncated) }, () => Result.succeed([])),
            Match.when({ wantedContainer: Option.isSome }, ({ wantedContainer: held }) => Result.fail(this.#refuse(subject, held.value.locator, caption(held.value.kind, Option.flatMap(held.value.title, label), Option.none())))),
            Match.orElse(() => Result.succeed([])),
        );
    }

    resolve(at: Ref | string): Result.Result<Node, Refusal> {
        const seek = (recalling: boolean) => (Predicate.isNumber(at) ? this.#seek(at, recalling) : this.#follow(at, recalling));
        const { nodes, paths } = InterfaceOutline.#remembered(this);
        return Option.match(Predicate.isString(at) ? Record.get(paths, at) : Option.none(), {
            onNone: () => Result.orElse(seek(false), (error) => (Predicate.isTagged(error, 'SearchError') && error.reason._tag === 'Ambiguous' ? Result.fail(error) : seek(true))),
            onSome: (found) => {
                const given = `${at}`;
                return Array.match(withoutOpenedMenus(this.nodes.filter(({ path }) => Option.exists(path, (title) => SearchMatcher.default.equivalence(title, given)))), {
                    onNonEmpty: (matching) => (Predicate.isTupleOf(matching, 1) ? Result.succeed(matching[0]) : seek(false)),
                    onEmpty: () => {
                        const lost = !found.live && Option.contains(found.path, given) && Result.isFailure(this.openers(found));
                        const reachable = lost ? nodes.filter((node) => Option.contains(node.path, given) && Result.isSuccess(this.openers(node))) : [];
                        return Result.succeed(Predicate.isTupleOf(reachable, 1) ? reachable[0] : found);
                    },
                });
            },
        });
    }

    #open(locator: string): readonly Container[] {
        return (InterfaceOutline.#shown(this).located[locator] ?? []).map(Struct.get('element')).filter(isContainer);
    }

    #refuse(subject: string, locator: string, known: string) {
        return Array.match(this.#open(locator), {
            onEmpty: () =>
                AutomationError.of({ _tag: 'notOpen' }, subject, {
                    values: this.unvisited.pipe(
                        HashMap.values,
                        Array.findFirst(({ node: { element }, gone }) => Option.map(Option.all({ held: Option.filter(Option.liftPredicate(element, isContainer), (each) => each.locator === locator), facts: gone }), ({ held, facts }) => [captionOf(held), ...facts])),
                        Option.getOrElse(() => [known]),
                    ),
                }),
            onNonEmpty: (open) => AutomationError.of({ _tag: 'absent' }, subject, { values: open.map(captionOf) }),
        });
    }

    #seek(ref: Ref, recalling: boolean): Result.Result<Node, Refusal> {
        const { located } = InterfaceOutline.#shown(this);
        const lapsed = HashMap.get(this.unvisited, ref).pipe(Option.flatMap(({ node, gone }) => Option.as(gone, node)));
        return Option.map(this.get(ref), (node) => Result.succeed<Node>(node)).pipe(
            Option.orElse(() =>
                Option.map(lapsed, ({ element, containers }) => {
                    const shut = Array.lastNonEmpty(containers);
                    const again =
                        element._tag === 'option'
                            ? Option.none()
                            : Record.get(located, element.locator).pipe(
                                  Option.map(Array.headNonEmpty<Node>),
                                  Option.orElse(() => (recalling ? Record.get(InterfaceOutline.#remembered(this).located, element.locator) : Option.none())),
                              );
                    return Result.fromOption(again, () => this.#refuse(`${ref}`, shut.locator, captionOf(shut)));
                }),
            ),
            Option.orElse(() =>
                HashMap.get(this.interned, ref).pipe(
                    Option.flatMap((locator) => Array.head(this.locate(locator))),
                    Option.map(Result.succeed),
                ),
            ),
            Option.getOrElse(() => Result.fail(AutomationError.of({ _tag: 'absent' }, `reference ${ref}`, { values: ['in no read of this handle'] }))),
        );
    }

    #follow(at: string, recalling: boolean): Result.Result<Node, Refusal> {
        const { nodes } = this;
        const { last, descends } = split(at);
        const pools: readonly (readonly Node[])[] = recalling ? [nodes, this.recall()] : [nodes];
        const miss = (candidates: readonly Node[], reason: SearchError['reason']['_tag'] = 'Missing') =>
            SearchError.of({ reason: { _tag: reason }, subject: 'control, option, or container', query: Option.some(at), candidates: candidates.flatMap((node) => (node.live ? [[node.element.ref, ...Option.toArray(node.path)].join(' ')] : Option.toArray(node.uniquePath))) });
        return Array.findFirst(Array.cartesian(pools, [(name: string) => SearchMatcher.default.equivalence(name, last), SearchMatcher.default.containsWords(last)]), ([pool, test]) =>
            Option.liftPredicate(
                pool.filter((each) => Option.exists(each.name, test) && descends(each.above)),
                Array.isReadonlyArrayNonEmpty,
            ),
        ).pipe(
            Option.getOrElse((): readonly Node[] => [
                ...new Set(nodes.filter(({ element, above }) => element._tag === 'control' && element.section !== undefined && SearchMatcher.default.equivalence(element.section, last) && descends(Array.dropRight(above, 1))).flatMap(({ containers }) => Option.toArray(this.get(Array.lastNonEmpty(containers).ref)))),
            ]),
            Array.match({
                onEmpty: () => Result.fail(miss(rankNames(pools.flat(), last).map(Struct.get('item')))),
                onNonEmpty: (several) =>
                    Result.map(
                        Result.liftPredicate(withoutOpenedMenus(several), Predicate.isTupleOf(1), (many) => miss(many, 'Ambiguous')),
                        Array.headNonEmpty,
                    ),
            }),
        );
    }

    // --- [TRANSITIONS]

    fill(refs: readonly Ref[]) {
        return new InterfaceOutline({
            ...this,
            filled: HashMap.setMany(
                this.filled,
                refs.map((ref) => [ref, this.tree.sequence] as const),
            ),
        });
    }

    narrow(elements: readonly InterfaceElement[]) {
        return new InterfaceOutline({ ...this, tree: { ...this.tree, elements }, unvisited: HashMap.empty() });
    }

    close({ sequence, ref, facts }: { readonly sequence: number; readonly ref: Ref; readonly facts: readonly string[] }): InterfaceOutline {
        return Option.isSome(this.get(ref)) || HashMap.has(this.unvisited, ref) ? this.merge({ sequence, elements: [] }, { _tag: 'closed', ref, facts }) : this;
    }

    merge(
        stated: InterfaceTree,
        cause: typeof InterfaceTree.Scope.Type | { readonly _tag: 'closed'; readonly ref: Ref; readonly facts: readonly string[] },
        { map = this.map, sourcePaths = HashMap.empty() }: { readonly map?: InterfaceMap; readonly sourcePaths?: InterfaceOutline['sourcePaths'] } = {},
    ): InterfaceOutline {
        const { nodes, snapshots, tree, unvisited } = this;
        const whole = cause._tag === 'application';
        const facts = cause._tag === 'closed' ? cause.facts : [];
        const statedNodes = flatten(stated.elements, [], []);
        const seenWhole = (ref: Ref) => snapshots.pipe(HashMap.get(ref), Option.exists(Struct.get('whole')));
        const newer = (ref: Ref) =>
            snapshots.pipe(
                HashMap.get(ref),
                Option.exists(({ sequence }) => sequence > stated.sequence),
            );
        const fresh = HashMap.fromIterable(statedNodes.flatMap(({ element }) => (isContainer(element) && !newer(element.ref) ? [[element.ref, element] as const] : [])));
        const held = (ref: Ref) => Option.flatMap(this.get(ref), ({ element }) => Option.filter(Option.liftPredicate(element, isContainer), (version) => version.ref === ref));
        const gone = ({ ref }: Container) => !HashMap.has(fresh, ref) && !newer(ref) && ((cause._tag === 'closed' && ref === cause.ref) || (whole && seenWhole(ref)));
        const openerContainer = cause._tag === 'menu' ? Option.map(this.get(cause.ref), ({ containers }) => Array.lastNonEmpty(containers).ref) : Option.none();
        const rootRefs = new Set(tree.elements.map((root) => root.ref));
        const rooted = stated.elements.filter(isContainer).filter(({ ref }) => HashMap.has(fresh, ref));
        const roots = new Set(rooted.map(({ ref }) => ref));
        const adopt = (ref: Ref) => (Option.contains(openerContainer, ref) ? rooted.filter((root) => Option.isNone(held(root.ref))).map(graft) : []);
        const graft = (version: Container): Container => ({
            ...version,
            children: [
                ...version.children.filter((child) => !isContainer(child) || HashMap.has(fresh, child.ref)).map(InterfaceElement.matchOrElse({ container: graft }, Function.identity)),
                ...Option.match(held(version.ref), { onNone: Array.empty<InterfaceElement>, onSome: ({ children }) => sift(children) }),
                ...adopt(version.ref),
            ],
        });
        const sift = (elements: readonly InterfaceElement[]): readonly InterfaceElement[] =>
            elements
                .filter(isContainer)
                .flatMap((kept) =>
                    fresh.pipe(
                        HashMap.get(kept.ref),
                        Option.match({ onSome: (version) => (roots.has(version.ref) && !rootRefs.has(version.ref) ? [graft(version)] : []), onNone: () => (gone(kept) ? sift(kept.children) : [{ ...kept, children: [...kept.children.filter(Predicate.not(isContainer)), ...sift(kept.children), ...adopt(kept.ref)] }]) }),
                    ),
                );
        const owned = (listed: readonly Live[]) =>
            Map.groupBy(
                listed.filter(({ element }) => !isContainer(element)),
                ({ containers }) => Array.lastNonEmpty(containers).ref,
            );
        const nodesAfter = owned(statedNodes);
        const nodesBefore = owned(nodes);
        const versions = HashMap.toValues(fresh).map((version) => {
            const listed = (nodesAfter.get(version.ref) ?? []).map(({ element }) => element);
            const refs = new Set(listed.map(({ ref }) => ref));
            const controls = listed.filter(InterfaceElement.isAnyOf(['control']));
            const rows = Number.sumAll(controls.filter(({ kind }) => kind === 'collection').map(({ total = 0 }) => total));
            return { version, short: version.truncated || rows > Array.countBy(controls, ({ kind }) => kind === 'row'), lacking: (nodesBefore.get(version.ref) ?? []).filter(({ element }) => !refs.has(element.ref)) };
        });
        const dropped = nodes.filter(({ containers }) => gone(Array.lastNonEmpty(containers)));
        const complete = new Set(versions.filter(({ short }) => !short).map(({ version }) => version.locator));
        const placed = new Set(statedNodes.flatMap(({ element }) => (element._tag === 'option' ? [] : [element.locator])));
        const present = new Set(statedNodes.map(({ element }) => element.ref));
        return new InterfaceOutline({
            ...this,
            map,
            tree: {
                sequence: Number.max(tree.sequence, stated.sequence),
                elements: [...rooted.filter(({ ref }) => rootRefs.has(ref) || (Option.isNone(openerContainer) && Option.isNone(held(ref)))).map(graft), ...sift(tree.elements)],
                ...Struct.pick(whole && stated.sequence >= tree.sequence ? stated : tree, ['pointer']),
            },
            snapshots: HashMap.setMany(
                snapshots,
                [
                    ...HashMap.keys(fresh),
                    ...dropped
                        .map(({ element }) => element)
                        .filter(isContainer)
                        .map(({ ref }) => ref),
                ].map((ref) => [ref, { sequence: stated.sequence, whole: whole || seenWhole(ref) }] as const),
            ),
            unvisited: pipe(
                unvisited,
                HashMap.filter(({ node: { containers, element }, gone: lost }) => Option.isNone(lost) || !complete.has(Array.lastNonEmpty(containers).locator) || (element._tag !== 'option' && placed.has(element.locator))),
                HashMap.map((lost) => (cause._tag === 'closed' && Option.isSome(lost.gone) && Array.lastNonEmpty(lost.node.containers).ref === cause.ref ? { ...lost, gone: Option.some(facts) } : lost)),
                HashMap.setMany(versions.flatMap(({ short, lacking }) => lacking.map((node) => [node.element.ref, { node, gone: short ? Option.none<readonly string[]>() : Option.some<readonly string[]>([]) }] as const))),
                HashMap.setMany(dropped.map((node) => [node.element.ref, { node, gone: Option.some(facts) }] as const)),
                HashMap.filter((_, ref) => !present.has(ref)),
            ),
            sourcePaths: HashMap.union(this.sourcePaths, sourcePaths),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContainer = InterfaceElement.isAnyOf(['container']);
const holder = (node: Node) => (node.live ? Option.none() : Option.some(Array.lastNonEmpty(node.containers)));
const inMenu = ({ containers }: Node) => Array.lastNonEmpty<Pick<Container, 'kind'>>(containers).kind === 'menu';

// --- [PATHS]

const label = flow(Option.fromUndefinedOr<string | undefined>, Option.map(flow(String.replaceAll(/\s+/gv, ' '), String.trim, String.replace(/ ?[:：]$/v, ''))), Option.filter(String.isNonEmpty));
const trace = (above: readonly string[], name: Option.Option<string>) => ({ above, name, path: Option.map(Option.liftPredicate([...above, ...Option.toArray(name)], Array.isReadonlyArrayNonEmpty), Array.join(' > ')) }) as const;
const sameLast = (trail: readonly string[], title: Option.Option<string>) => Option.exists(Option.all([title, Array.last(trail)]), ([text, previous]) => SearchMatcher.default.equivalence(previous, text));
const under = (segments: readonly string[]) => {
    const tests = segments.map((segment) => SearchMatcher.default.containsWords(segment));
    return (above: readonly string[]) => Array.isReadonlyArrayEmpty(above.reduce((left, held) => (Option.exists(Array.head(left), (test) => test(held)) ? Array.drop(left, 1) : left), tests));
};
const split = (at: string) => {
    const segments = InterfaceOutline.segments(at);
    return { last: Option.getOrElse(Array.last(segments), () => ''), descends: under(Array.dropRight(segments, 1)) };
};
const lineage = (controls: Entry['controls'], at: Option.Option<string>, seen: HashSet.HashSet<string>): readonly string[] =>
    Option.gen(function* () {
        const held = yield* Option.filter(at, (locator) => !HashSet.has(seen, locator));
        const control = yield* Record.get(controls, held);
        return [...lineage(controls, control.parent, HashSet.add(seen, held)), ...Option.toArray(control.section), ...control.label.pipe(Option.map(Struct.get('text')), Option.flatMap(label), Option.toArray)];
    }).pipe(Option.getOrElse(Array.empty<string>));

// --- [NAMES]

const caption = (kind: Container['kind'], title: Option.Option<string>, ref: Option.Option<Ref>) => [kind, ...Option.toArray(title), ...Option.toArray(ref)].join(' ');
const captionOf = ({ kind, title, ref }: Container) => caption(kind, label(title), Option.some(ref));
const nameOf = ({ uniquePath, path }: Node) => Option.orElse(uniquePath, () => path);
const texts = (each: Node) => [
    ...Option.toArray(each.name),
    ...Option.toArray<typeof InterfaceElement.AttributeValue.Type | typeof InterfaceElement.Scalar.Type>(each.value)
        .map((value) => (Predicate.hasProperty(value, 'value') ? value.value : value))
        .filter(Predicate.isString),
    ...Match.value(each).pipe(
        Match.when({ live: true }, ({ element }) => [...Array.fromNullishOr(element.help), ...(element._tag === 'control' ? (element.labels ?? []) : [])]),
        Match.when({ element: { _tag: 'control' } }, ({ element }) => [...Option.toArray(element.help), ...Option.getOrElse(element.labels, Array.empty<string>)]),
        Match.orElse(Array.empty<string>),
    ),
];
const rankNodes = SearchMatcher.default.rank({ fields: { text: { value: texts, initials: false } } });
const rankNames = SearchMatcher.default.rank({ fields: { name: { value: ({ name }: Node) => Option.toArray(name), initials: false } } });

// --- [NODES]

const flatten = (elements: readonly InterfaceElement[], above: readonly string[], containers: readonly Container[]): readonly Live[] =>
    elements.flatMap((element) => {
        const { named, value } = InterfaceElement.match(element, {
            container: (held): { readonly named: string | undefined; readonly value: Live['value'] } => ({ named: held.title, value: Option.none() }),
            control: (held) => (held.kind === 'label' && held.value?._tag === 'text' ? { named: held.value.value, value: Option.none() } : { named: held.label?.text, value: Option.fromUndefinedOr(held.value) }),
            option: (held) => ({ named: held.label, value: Option.none() }),
        });
        const traced = trace(element._tag === 'control' ? [...above, ...Array.fromNullishOr(element.section)] : above, label(named));
        const within = isContainer(element) ? [...containers, element] : containers;
        const below = flatten(element.children, [...traced.above, ...Option.toArray(traced.name)], within);
        return Array.match(within, { onEmpty: () => below, onNonEmpty: (held) => [{ ...traced, live: true as const, element, containers: held, uniquePath: Option.none(), value }, ...below] });
    });
const withoutOpenedMenus = (matched: readonly Node[]) => {
    const openers = matched.filter(InterfaceOutline.isMenuOpener);
    return matched.filter(
        (menu) =>
            !menu.live ||
            !isContainer(menu.element) ||
            menu.element.kind !== 'menu' ||
            !openers.some(({ element, containers, name }) => element.opens === menu.element.ref || (Option.exists(Array.get(menu.containers, menu.containers.length - 2), ({ ref }) => ref === Array.lastNonEmpty(containers).ref) && sameLast(Option.toArray(name), menu.name))),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceOutline };
