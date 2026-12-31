import { SearchError } from '@rasm/search/errors';
import { SearchMatcher } from '@rasm/search/matcher';
import { Array, Data, DateTime, Effect, flow, Function, HashMap, HashSet, Match, Number, Option, Order, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Action } from '#/action';
import type { Instance } from '#/application/instance';
import { AutomationError } from '#/errors';
import type { InterfaceDescription } from '#/interface/description';
import { InterfaceElement } from '#/interface/element';
import { InterfaceMap } from '#/interface/map';
import { InterfaceTree } from '#/interface/tree';

// --- [VALUES] --------------------------------------------------------------------------

const ContainerKind = InterfaceElement.cases.container.fields.kind;

// --- [TYPES] ---------------------------------------------------------------------------

type Ref = typeof InterfaceElement.Ref.Type;
type Locator = typeof InterfaceElement.Locator.Type;
type Container = typeof InterfaceElement.cases.container.Type;
type Control = typeof InterfaceElement.cases.control.Type;
type Entry = InterfaceMap['containers'][string];
type Press = Omit<typeof Action.Step.cases.press.Type, '_tag' | 'at'>;
type Live = ReturnType<typeof labelPath> & { readonly live: true; readonly element: InterfaceElement; readonly containers: Array.NonEmptyReadonlyArray<Container> };
type Owner = Pick<Container, 'locator'> & Pick<Entry['container'], 'kind' | 'openers'> & { readonly title: string | undefined; readonly trail: readonly string[] };
type Remembered = ReturnType<typeof labelPath> & {
    readonly live: false;
    readonly element: { readonly _tag: 'container' | 'control'; readonly locator: Locator; readonly kind: Owner['kind'] | Control['kind']; readonly help?: string | undefined; readonly labels?: readonly string[] | undefined; readonly value?: typeof InterfaceElement.Scalar.Type | undefined };
    readonly containers: readonly [Owner];
};
type Node = Live | Remembered;
type Route = Array.NonEmptyReadonlyArray<Node>;
type Refusal = AutomationError | SearchError;
interface Collection {
    readonly ref: Ref;
    readonly locator: Locator;
    readonly owner: Ref;
    readonly total: number;
    readonly sequence: number;
}

class InterfaceOutline extends Data.Class<{
    readonly instance: Instance['instance'];
    readonly watch: string | undefined;
    readonly sequence: number;
    readonly pointer: InterfaceTree['pointer'];
    readonly containers: ReturnType<typeof InterfaceTree.flatten>;
    readonly map: InterfaceMap;
    readonly containerReads: HashMap.HashMap<Ref, { readonly sequence: number; readonly whole: boolean }>;
    readonly staleNodes: HashMap.HashMap<Ref, { readonly node: Live; readonly closeFacts: Option.Option<readonly string[]> }>;
    readonly sourcePaths: HashMap.HashMap<Ref, typeof InterfaceDescription.LocatorPath.Type>;
    readonly rowsRead: HashMap.HashMap<Ref, Collection>;
    readonly interned: HashMap.HashMap<Locator, Ref>;
}> {
    static readonly Kinds = { isWindow: Schema.is(ContainerKind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt'])), isMenu: Schema.is(ContainerKind.pick(['menuBar', 'menu'])), isTransient: Schema.is(ContainerKind.pick(['menuBar', 'menu', 'statusItem'])) };
    static readonly make = ({ instance, watch, tree = { sequence: 0, elements: [] }, map = InterfaceMap.empty }: { readonly instance: Instance['instance']; readonly watch?: string | undefined; readonly tree?: InterfaceTree | undefined; readonly map?: InterfaceMap | undefined }) =>
        new InterfaceOutline({ instance, watch, map, sequence: 0, pointer: undefined, containers: [], containerReads: HashMap.empty(), staleNodes: HashMap.empty(), sourcePaths: HashMap.empty(), rowsRead: HashMap.empty(), interned: HashMap.empty() }).merge(tree, { _tag: 'application' });
    static readonly isMenuOpener = (node: Node): node is Live & { readonly element: Control } => node.live && node.element._tag === 'control' && ((node.element.kind !== 'choice' && node.element.opens !== undefined) || (node.element.opensPopup === true && InterfaceOutline.Kinds.isMenu(ownerOf(node).kind)));
    static readonly windowOf = ({ containers }: Live) => containers.findLast((each) => each.window !== undefined)?.window;
    static readonly scopeOf = Match.fn((node: Node, _: Pick<typeof InterfaceTree.Scope.cases.rows.Type, 'from' | 'count'>) => node).pipe(
        Match.withReturnType<Option.Option<typeof InterfaceTree.Scope.Type>>(),
        Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element: { ref } }, _, { from, count }) => Option.some({ _tag: 'rows', ref, from, count })),
        Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element: { ref } }) => Option.some({ _tag: 'text', ref })),
        Match.when(InterfaceOutline.isMenuOpener, ({ element: { ref } }) => Option.some({ _tag: 'menu', ref })),
        Match.when({ live: true }, (node) => Option.some({ _tag: 'container', ref: ownerOf(node).ref })),
        Match.orElse(() => Option.none()),
    );

    static readonly contentContainers = ({ elements }: InterfaceTree) => elements.filter(isContainer).filter(({ kind }) => !InterfaceOutline.Kinds.isMenu(kind));
    static readonly rows = (collection: InterfaceElement) => Array.countBy(collection.children, (child) => child._tag === 'control' && child.kind === 'row');
    static readonly segments = (path: string) => String.split(path, '>').map(String.trim).filter(String.isNonEmpty);

    // --- [VIEWS]

    static readonly #liveIndex = Function.memoize(({ tree, staleNodes, interned }: InterfaceOutline) => {
        const treeNodes = flatten(tree.elements, [], []);
        const carried = Array.fromIterable(HashMap.values(staleNodes)).flatMap(({ node, closeFacts }) => (Option.isNone(closeFacts) ? [node] : []));
        const nodes = [...treeNodes, ...carried];
        return {
            nodes,
            byRef: new Map([...treeNodes.flatMap((node) => (node.element._tag === 'control' && node.element.opens !== undefined ? [[node.element.opens, node] as const] : [])), ...[...carried, ...treeNodes].map((node) => [node.element.ref, node] as const)]),
            located: Map.groupBy(nodes, ({ element }) => Option.getOrUndefined(locatorOf(element))),
            locators: new Map([...Array.map(HashMap.toEntries(interned), ([locator, ref]) => [ref, locator] as const), ...nodes.flatMap(({ element }) => Option.toArray(locatorOf(element)).map((locator) => [element.ref, locator] as const))]),
        };
    });
    static readonly #rememberedIndex = Function.memoize((outline: InterfaceOutline) => {
        const { containers } = outline.map;
        const { located } = InterfaceOutline.#liveIndex(outline);
        const trailOf = (locator: Locator, visited: HashSet.HashSet<string>): readonly string[] =>
            Option.match(Record.get(containers, locator), {
                onNone: Array.empty<string>,
                onSome: ({ container: { openers, title } }) => {
                    const firstOpener = Array.findFirst(
                        Array.sortWith(openers, ({ stats }) => stats.first, DateTime.Order),
                        (opener) => !HashSet.has(visited, opener.container),
                    );
                    const above = Option.match(firstOpener, { onNone: Array.empty<string>, onSome: ({ container, control }) => [...trailOf(container, HashSet.add(visited, container)), ...lineage(containers[container]?.controls ?? {}, Option.some(control), HashSet.empty())] });
                    const name = Option.flatMap(title, label);
                    return [...(endsWithTitle(above, name) ? Array.dropRight(above, 1) : above), ...Option.toArray(name)];
                },
            });
        const listed = Array.sortWith(Record.toEntries(containers), ([, { container }]) => container.stats.first, DateTime.Order).flatMap(([locator, { container, controls }]): readonly Remembered[] => {
            const { kind, openers } = container;
            const names = trailOf(locator, HashSet.make(locator));
            const trail = Array.isReadonlyArrayEmpty(names) ? [kind] : names;
            const title = Option.orElse(Option.flatMap(container.title, label), () => Option.as(Option.liftPredicate(names, Array.isReadonlyArrayEmpty), kind));
            const owner = { locator, kind, openers, title: Option.getOrUndefined(container.title), trail };
            const current = Record.toEntries(controls).filter(([, { retired }]) => Option.isNone(retired));
            return [
                { ...labelPath(Option.isSome(title) ? Array.dropRight(trail, 1) : trail, title), live: false, element: { _tag: 'container', locator, kind }, containers: [owner] },
                ...Array.sortWith(current, ([, { stats }]) => stats.first, DateTime.Order).map(([controlLocator, { parent, section, help, labels, value, ...control }]): Remembered => ({
                    ...labelPath(
                        [...trail, ...lineage(controls, parent, HashSet.make(controlLocator)), ...Option.toArray(section)],
                        Option.flatMap(control.label, ({ text }) => label(text)),
                    ),
                    live: false,
                    element: { _tag: 'control', locator: controlLocator, kind: control.kind, help: Option.getOrUndefined(help), labels: Option.getOrUndefined(labels), value: Option.getOrUndefined(value) },
                    containers: [owner],
                })),
            ];
        });
        const isAddressed = ({ element, name }: Remembered) => element._tag === 'container' || Option.isSome(name);
        const [, numbered] = Array.mapAccum(listed, HashMap.empty<string, number>(), (counts, each) => {
            const path = Option.getOrElse(each.path, () => '');
            const count = Option.getOrElse(HashMap.get(counts, path), () => 0) + 1;
            return isAddressed(each) ? [HashMap.set(counts, path, count), count === 1 ? each : { ...each, path: Option.some(`${path} #${count}`) }] : [counts, each];
        });
        const nodes = numbered.filter(({ element }) => !located.has(element.locator));
        return {
            nodes,
            paths: new Map(numbered.filter(isAddressed).flatMap((each) => Option.toArray(Option.all([each.path, only<Node>(located.get(each.element.locator) ?? [each])])))),
            located: new Map(nodes.map((each) => [each.element.locator, each])),
            controlsByContainer: Map.groupBy(
                nodes.filter(({ element }) => element._tag === 'control'),
                (each) => ownerOf(each).locator,
            ),
        };
    });

    get tree(): InterfaceTree {
        const { sequence, pointer, containers } = this;
        return { sequence, elements: InterfaceTree.nest(containers), ...(pointer !== undefined && { pointer }) };
    }

    get nodes(): readonly Live[] {
        return InterfaceOutline.#liveIndex(this).nodes;
    }

    get(ref: Ref): Option.Option<Live> {
        return Option.fromUndefinedOr(InterfaceOutline.#liveIndex(this).byRef.get(ref));
    }

    locator(ref: Ref) {
        return Option.fromUndefinedOr(InterfaceOutline.#liveIndex(this).locators.get(ref));
    }

    descendants(ref: Ref) {
        const { byRef } = InterfaceOutline.#liveIndex(this);
        return Array.flatMapNullishOr(descend(byRef.get(ref)?.element.children ?? []), (child) => byRef.get(child.ref));
    }

    page({ ref, from, count }: typeof InterfaceTree.Scope.cases.rows.Type, total?: number) {
        const collection = InterfaceOutline.#liveIndex(this).byRef.get(ref)?.element;
        const listed = collection?._tag === 'control' ? InterfaceOutline.rows(collection) : 0;
        const end = from + listed;
        const limit = total ?? (collection?._tag === 'control' ? collection.total : undefined);
        return { end, next: listed > 0 && (limit === undefined ? listed >= count : end < limit) ? Option.some(end) : Option.none<number>() };
    }

    isOpen(ref: Ref) {
        return Option.exists(this.get(ref), ({ element }) => element.ref === ref);
    }

    hasRead(container: Ref, sequence: number) {
        return Option.exists(HashMap.get(this.containerReads, container), (read) => sequence <= read.sequence);
    }

    locate(locator: Locator): readonly Node[] {
        return InterfaceOutline.#liveIndex(this).located.get(locator) ?? Array.fromNullishOr(InterfaceOutline.#rememberedIndex(this).located.get(locator));
    }

    recall(container?: Locator): readonly Remembered[] {
        const { nodes, controlsByContainer } = InterfaceOutline.#rememberedIndex(this);
        return container === undefined ? nodes : (controlsByContainer.get(container) ?? []);
    }

    region(target: Ref | readonly [x: number, y: number, ...rest: number[]], windows: readonly number[]) {
        const isMeant = (ref: Ref, [[left, top], [width, height]]: typeof InterfaceElement.Frame.Type) => (Predicate.isNumber(target) ? ref === target && width > 0 && height > 0 : target[0] >= left && target[0] < left + width && target[1] >= top && target[1] < top + height);
        const regions = this.nodes.flatMap((node) => {
            const { element } = node;
            const { ref } = element;
            const window = InterfaceOutline.windowOf(node);
            const isShown = !HashMap.has(this.staleNodes, ref) && (window === undefined || Array.isReadonlyArrayEmpty(windows) || windows.includes(window));
            const frame = Option.fromUndefinedOr(isShown && element._tag === 'control' && element.kind === 'region' ? element.frame : undefined);
            return Option.toArray(Option.all({ locator: HashMap.get(this.sourcePaths, ref), frame: Option.filter(frame, (area) => isMeant(ref, area)) })).map(({ locator, frame: [[left, top], [width, height]] }) => ({ locator, center: [left + width / 2, top + height / 2] as const, window }));
        });
        return only(regions);
    }

    collection(ref: Ref): Option.Option<Collection> {
        return Option.flatMap(this.get(ref), (node) => {
            const { element } = node;
            const { ref: owner } = ownerOf(node);
            const total = element._tag === 'control' && element.kind === 'collection' && !HashMap.has(this.staleNodes, ref) ? element.total : undefined;
            const read = Option.all({ locator: locatorOf(element), sequence: Option.map(HashMap.get(this.containerReads, owner), Struct.get('sequence')) });
            return total === undefined ? Option.none() : Option.map(read, (each) => ({ ref, owner, total, ...each }));
        });
    }

    partialCollections() {
        const short = this.nodes.filter(({ element }) => element._tag === 'control' && isShort(element));
        return Array.getSomes(short.map(({ element: { ref } }) => this.collection(ref))).filter((each) => !Option.contains(HashMap.get(this.rowsRead, each.ref), each));
    }

    // --- [SEARCH]

    find({ query = '', kind, among = [...this.nodes, ...this.recall()] }: { readonly query?: string | undefined; readonly kind?: Control['kind'] | undefined; readonly among?: readonly Node[] | undefined }) {
        const { last, descendsFrom } = parsePath(InterfaceOutline.segments(query));
        const foldedQuery = SearchMatcher.default.fold(last);
        const candidates = among.filter(({ above, element }) => descendsFrom(above) && (kind === undefined || ('kind' in element && element.kind === kind)));
        const ranked = rankNodes(candidates, last);
        const textMatches = [SearchMatcher.default.containsWords(last), (text: string) => SearchMatcher.default.fold(text).includes(foldedQuery)].map((test) => () => ranked.filter(({ item }) => texts(item).some(test)));
        return Array.sortWith(firstOf([...textMatches, () => rankStarts(candidates, last)]).map(Struct.get('item')), ({ live }) => live, Order.flip(Order.Boolean));
    }

    resolve(address: Ref | string): Result.Result<Node, Refusal> {
        return Predicate.isNumber(address) ? this.#resolveRef(address) : this.#resolvePath(address);
    }

    visible(address: Ref | string): Result.Result<{ readonly node: Live; readonly outline: InterfaceOutline }, Refusal> {
        return Result.flatMap(this.resolve(address), (node) => (node.live ? Result.succeed({ node, outline: this }) : Result.fail(AutomationError.of({ _tag: 'notOpen' }, `${address}`))));
    }

    unreadOpener(segments: readonly string[]) {
        const matched = firstOf(naming(this.nodes.filter(InterfaceOutline.isMenuOpener), parsePath(segments)));
        const outermost = segments.length === 1 ? matched.filter(({ above }) => Array.isReadonlyArrayEmpty(above)) : [];
        return Option.filter(only(Array.isReadonlyArrayNonEmpty(outermost) ? outermost : matched), ({ element: { opens } }) => {
            const opened = Option.flatMap(Option.fromUndefinedOr(opens), (ref) => this.get(ref));
            return !Option.exists(opened, ({ element }) => element.ref === opens && Array.isReadonlyArrayNonEmpty(element.children) && !(isContainer(element) && element.truncated));
        });
    }

    #resolveRef(ref: Ref): Result.Result<Node, Refusal> {
        const closedNode = Option.filter(HashMap.get(this.staleNodes, ref), ({ closeFacts }) => Option.isSome(closeFacts)).pipe(Option.map(Struct.get('node')));
        const stored = () => Option.match(closedNode, { onNone: () => this.locator(ref), onSome: ({ element }) => locatorOf(element) });
        return Result.fromOption(
            Option.orElse(this.get(ref), () => Option.flatMap(stored(), (locator): Option.Option<Node> => Array.head(this.locate(locator)))),
            () => Option.match(closedNode, { onNone: () => AutomationError.of({ _tag: 'absent' }, `reference ${ref}`, { values: ['in no read of this handle'] }), onSome: (node) => this.#refuse(`${ref}`, [node]) }),
        );
    }

    #resolvePath(address: string): Result.Result<Node, Refusal> {
        const { nodes } = this;
        const { nodes: recalled, paths } = InterfaceOutline.#rememberedIndex(this);
        const pathQuery = parsePath(InterfaceOutline.segments(address));
        const { last, descendsFrom } = pathQuery;
        const stored = () => {
            const exact = Array.fromNullishOr(paths.get(address));
            const ambiguous = Array.isReadonlyArrayEmpty(exact) ? [] : recalled.filter(({ above, name }) => [...above, ...Option.toArray(name)].join(' > ') === address);
            const reachable = Array.findFirst([...exact, ...ambiguous], (node) => Result.isSuccess(this.openers(node)));
            return Option.match(reachable, { onNone: () => exact, onSome: Array.of });
        };
        const sectioned = () => {
            const owners = nodes.filter(({ element, above }) => element._tag === 'control' && element.section !== undefined && SearchMatcher.default.equivalence(element.section, last) && descendsFrom(Array.dropRight(above, 1)));
            return Array.dedupe(owners.map((each) => ownerOf(each).ref)).flatMap((ref) => Option.toArray(this.get(ref)));
        };
        const matched = withoutOpenedMenus(firstOf<Node>([() => nodes.filter(({ path }) => Option.exists(path, (text) => SearchMatcher.default.equivalence(text, address))), stored, ...naming(nodes, pathQuery), sectioned, ...naming(recalled, pathQuery)]));
        return Result.fromOption(only(matched), () => {
            const near = Array.isReadonlyArrayEmpty(matched) ? rankNames([...nodes, ...recalled], last).map(Struct.get('item')) : matched;
            const candidates = near.map((node) => [...(node.live ? [node.element.ref] : []), ...Option.toArray(node.path)].join(' '));
            return SearchError.from({ _tag: Array.isReadonlyArrayEmpty(matched) ? 'Missing' : 'Ambiguous' }, 'control, option, or container', { query: address, candidates })();
        });
    }

    #open(node: Node): readonly Container[] {
        return (InterfaceOutline.#liveIndex(this).located.get(ownerOf<Container | Owner>(node).locator) ?? []).map(Struct.get('element')).filter(isContainer);
    }

    #refuse(subject: string, nodes: readonly Node[]) {
        const opened = nodes.map((node) => this.#open(node));
        const isOpen = opened.every(Array.isReadonlyArrayNonEmpty);
        const values = isOpen
            ? opened.flat().map(captionOf)
            : nodes.flatMap((node) => {
                  const owner = ownerOf<Container | Owner>(node);
                  const closedFacts = Array.findFirst(HashMap.values(this.staleNodes), ({ node: { element }, closeFacts }) => (element._tag === 'container' && element.locator === owner.locator ? Option.map(closeFacts, (facts) => [captionOf(element), ...facts]) : Option.none()));
                  return Option.getOrElse(closedFacts, () => [captionOf(owner)]);
              });
        return AutomationError.of({ _tag: isOpen ? 'absent' : 'notOpen' }, subject, { values: Array.dedupe(values) });
    }

    // --- [ACTING]

    openers(target: Node): Result.Result<readonly Node[], Refusal> {
        const start: Route = [target];
        const routes = Array.unfold({ level: [start], located: HashMap.empty<Locator, readonly Node[]>() }, ({ level, located }) => {
            const [locatedOpeners, extended] = Array.mapAccum(level, located, (earlier, route) => {
                const [node] = route;
                const opened = node.live ? [] : this.#open(node);
                const controls = node.live || Array.isReadonlyArrayNonEmpty(opened) ? [] : Array.dedupe(ownerOf(node).openers.map(Struct.get('control')));
                const newOpeners = controls.filter((control) => !HashMap.has(earlier, control)).map((control) => [control, this.locate(control)] as const);
                const now = HashMap.setMany(earlier, newOpeners);
                return [now, { route, opened, next: newOpeners.flatMap(([, nodes]) => nodes), isEnd: controls.every((control) => Array.isReadonlyArrayEmpty(HashMap.getUnsafe(now, control))) }];
            });
            const following = { level: extended.flatMap(({ route, next }) => next.map((node): Route => [node, ...route])), located: locatedOpeners };
            return Option.as(Option.liftPredicate(level, Array.isReadonlyArrayNonEmpty), [extended, following] as const);
        }).flat();

        // --- [CHOICE]

        const [visible, hidden] = Array.partition(routes, ({ route, opened, isEnd }) => (route[0].live || Option.exists(only(opened), Struct.get('truncated')) ? Result.succeed(route) : Result.fail({ node: route[0], route, opened, isEnd })));
        const ended = hidden.filter(Struct.get('isEnd'));
        const isAlone = ([node]: Route) => node === target || !Option.exists(locatorOf(node.element), (locator) => this.locate(locator).length !== 1);
        const nearest = Array.findFirst([...visible, ...ended.flatMap(({ node, route }) => (inMenu(node) ? [route] : []))], isAlone);
        return Result.fromOption(
            Option.map(nearest, (route) => Array.window(route, 2).flatMap(([node, next]) => (inMenu(next) ? [] : [node]))),
            () => {
                const rivals = [...visible.flatMap(([node]) => Option.toArray(node.path)), ...ended.flatMap(({ opened }) => (opened.length > 1 ? opened.map(captionOf) : []))];
                const subject = Option.getOrElse(target.path, () => (target.live ? `${target.element.ref}` : target.element.kind));
                return Array.isReadonlyArrayNonEmpty(rivals) ? SearchError.from({ _tag: 'Ambiguous' }, `item reaching ${subject}`, { candidates: rivals })() : this.#refuse(subject, (Array.isReadonlyArrayEmpty(ended) ? hidden : ended).map(Struct.get('node')));
            },
        );
    }

    press<E = never, R = never>(address: Node | Ref | string, { intern = () => Effect.succeed(HashMap.empty()), through, ...pressed }: Press & { readonly through?: Press['from'] | undefined; readonly intern?: (locators: readonly Locator[]) => Effect.Effect<InterfaceOutline['interned'], E, R> } = {}) {
        return Effect.gen({ self: this }, function* () {
            const resolved = Predicate.isObject(address) ? Result.succeed(address) : this.resolve(address);
            const target = yield* Effect.fromResult(Result.orElse(resolved, (refusal) => (Predicate.isNumber(address) && isAbsent(refusal) ? Result.succeed(address) : Result.fail(refusal))));
            const openers = Predicate.isNumber(target) ? [] : yield* Effect.fromResult(this.openers(target));
            const refs = yield* intern(Array.dedupe([...openers, target].flatMap((each) => (Predicate.isNumber(each) || each.live ? [] : [each.element.locator]))));
            const refOf = Match.type<Node | Ref>().pipe(
                Match.when(Predicate.isNumber, Option.some<Ref>),
                Match.when({ live: true }, ({ element }) => Option.some(element.ref)),
                Match.orElse(({ element }) => HashMap.get(refs, element.locator)),
            );
            const plan = (each: Node | Ref, options: Press) => {
                const { to } = options;
                const isPlain = through === undefined && options.action === undefined && options.from === undefined;
                const controlAddress = isPlain && to === undefined && options.range === undefined && !Predicate.isNumber(each) && each.element._tag === 'control' ? Option.some({ container: ownerOf<Container | Owner>(each).locator, control: each.element.locator }) : Option.none();
                const passed = Option.flatMap(controlAddress, (control) => this.map.route(control));
                return Option.map(refOf(each), (ref) => ({
                    ref,
                    step: Action.Step.cases.press.make({ ...options, at: ref, ...Option.getOrUndefined(Option.bindTo(passed, 'from')) }),
                    proving: Option.bindTo(controlAddress, 'address'),
                    operation: isPlain && options.range === undefined && !isCopied(to) ? Option.map(HashMap.get(this.sourcePaths, ref), (locator) => ({ _tag: 'press' as const, locator, ...(to !== undefined && { to }) })) : Option.none(),
                }));
            };
            const steps = Option.all(
                Array.append(
                    openers.map((each) => plan(each, {})),
                    plan(target, pressed),
                ),
            );
            return yield* Effect.fromOption(steps, () => AutomationError.of({ _tag: 'absent' }, Predicate.isObject(address) ? Option.getOrElse(address.path, () => address.element._tag) : `${address}`, { values: ['no reference from the server'] }));
        });
    }

    // --- [TRANSITIONS]

    markRowsRead(completed: readonly Collection[]) {
        const current = completed.filter((each) => Option.contains(this.collection(each.ref), each));
        return new InterfaceOutline({
            ...this,
            rowsRead: HashMap.setMany(
                this.rowsRead,
                current.map((each) => [each.ref, each] as const),
            ),
        });
    }

    narrow({ sequence, elements }: InterfaceTree) {
        const read = new Set(InterfaceTree.flatten(elements).map(Struct.get('ref')));
        const isAccepted = ({ ref }: Container) => read.has(ref) && Option.exists(HashMap.get(this.containerReads, ref), (row) => row.sequence === sequence);
        return new InterfaceOutline({ ...this, containers: this.containers.filter(isAccepted), staleNodes: HashMap.empty() });
    }

    close({ sequence, ref, facts }: { readonly sequence: number; readonly ref: Ref; readonly facts: readonly string[] }): InterfaceOutline {
        const isNews = Option.exists(HashMap.get(this.containerReads, ref), (row) => row.sequence < sequence || (row.sequence === sequence && this.containers.some((each) => each.ref === ref)));
        return isNews ? this.merge({ sequence, elements: [] }, { _tag: 'closed', ref, facts }) : this;
    }

    merge(
        newTree: InterfaceTree,
        cause: typeof InterfaceTree.Scope.Type | { readonly _tag: 'closed'; readonly ref: Ref; readonly facts: readonly string[] },
        { map = this.map, sourcePaths = HashMap.empty() }: { readonly map?: InterfaceMap; readonly sourcePaths?: InterfaceOutline['sourcePaths'] } = {},
    ): InterfaceOutline {
        const isWhole = cause._tag === 'application';
        const [closed, facts] = cause._tag === 'closed' ? [cause.ref, cause.facts] : [undefined, []];
        const openerOwner = cause._tag === 'menu' ? Option.getOrUndefined(Option.map(this.get(cause.ref), (opener) => ownerOf(opener).ref)) : undefined;
        const snapshotOf = (ref: Ref) => Option.getOrUndefined(HashMap.get(this.containerReads, ref));
        const isNewer = (ref: Ref) => (snapshotOf(ref)?.sequence ?? 0) > newTree.sequence;

        // --- [CONTAINERS]

        const currentContainers = new Map(this.containers.map((each) => [each.ref, each]));
        const read = new Map(
            InterfaceTree.flatten(newTree.elements)
                .filter(({ ref, parent }) => !isNewer(ref) && (parent === undefined || !isNewer(parent) || currentContainers.has(ref)))
                .map((each) => [each.ref, each]),
        );
        const closedRefs = new Set([...Array.fromNullishOr(closed), ...[...currentContainers.keys()].filter((ref) => !read.has(ref) && !isNewer(ref) && isWhole && snapshotOf(ref)?.whole === true)]);
        const nearestOpen = (ref: Ref | undefined): Ref | undefined => (ref !== undefined && closedRefs.has(ref) ? nearestOpen(currentContainers.get(ref)?.parent) : ref);
        const borrowedParent = (ref: Ref) => (isWhole ? undefined : (currentContainers.get(ref) ?? { parent: openerOwner }).parent);
        const parents = new Map([...this.containers.map((each) => [each.ref, nearestOpen(each.parent)] as const), ...read.values().map((each) => [each.ref, nearestOpen(each.parent ?? borrowedParent(each.ref))] as const)]);
        const isUnder = (ref: Ref | undefined, target: Ref, visited: HashSet.HashSet<Ref>): boolean => ref !== undefined && (ref === target || (!HashSet.has(visited, ref) && isUnder(parents.get(ref), target, HashSet.add(visited, ref))));
        const inherited = [...parents.keys()].toReversed().filter((ref) => read.get(ref)?.parent === undefined);
        const roots = inherited.reduce((found, ref) => (isUnder(parents.get(ref), ref, found) ? HashSet.add(found, ref) : found), HashSet.empty<Ref>());
        const withParent = (each: InterfaceOutline['containers'][number]) => ({ ...each, parent: HashSet.has(roots, each.ref) ? undefined : parents.get(each.ref) });
        const newContainers = new Map([...read.values()].map((each) => [each.ref, withParent(each)]));

        // --- [ELEMENTS]

        const elements = descend([...newContainers.values()]);
        const treeRefs = new Set(elements.map(Struct.get('ref')));
        const shownLocators = new Set(Array.getSomes(elements.map(locatorOf)));
        const [complete, partial] = Array.partition([...newContainers.values()], (each) => (isShort(each) ? Result.fail(each.ref) : Result.succeed(each.locator)));
        const completeLocators = new Set(complete);
        const partialRefs = new Set(partial);
        const missingNodes = this.nodes.flatMap((node) => {
            const { ref } = ownerOf(node);
            const closeFacts = partialRefs.has(ref) ? Option.none() : Option.some(closedRefs.has(ref) ? facts : []);
            return !treeRefs.has(node.element.ref) && (closedRefs.has(ref) || newContainers.has(ref)) ? [[node.element.ref, { node, closeFacts }] as const] : [];
        });
        const omitted = new Set(missingNodes.flatMap(([, { node, closeFacts }]) => (Option.isSome(closeFacts) ? addressed(node.element) : [])));
        const isSuperseded = (ref: Ref) => treeRefs.has(ref) || closedRefs.has(ref) || omitted.has(ref);
        const reachable = new Set([...elements.flatMap(addressed), ...Array.flatMapNullishOr([...newContainers.values()], Struct.get('parent'))]);
        const stillStale = HashMap.filter(this.staleNodes, ({ node, closeFacts }) => isNewer(ownerOf(node).ref) || Option.isNone(closeFacts) || !completeLocators.has(ownerOf(node).locator) || Option.exists(locatorOf(node.element), (locator) => shownLocators.has(locator)));
        return new InterfaceOutline({
            ...this,
            map,
            sequence: Number.max(this.sequence, newTree.sequence),
            pointer: isWhole && newTree.sequence >= this.sequence ? newTree.pointer : this.pointer,
            containers: [...newContainers.values(), ...this.containers.filter(({ ref }) => !newContainers.has(ref) && !closedRefs.has(ref)).map(withParent)],
            containerReads: HashMap.setMany(
                this.containerReads,
                [...newContainers.keys(), ...closedRefs].map((ref) => [ref, { sequence: newTree.sequence, whole: isWhole || snapshotOf(ref)?.whole === true }] as const),
            ),
            staleNodes: stillStale.pipe(
                HashMap.map((each) => (Option.isSome(each.closeFacts) && ownerOf(each.node).ref === closed ? { ...each, closeFacts: Option.some(facts) } : each)),
                HashMap.setMany(missingNodes),
                HashMap.removeMany(treeRefs),
            ),
            sourcePaths: HashMap.union(
                HashMap.filter(this.sourcePaths, (_, ref) => !isSuperseded(ref)),
                HashMap.filter(sourcePaths, (_, ref) => reachable.has(ref) && !isNewer(ref)),
            ),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContainer = InterfaceElement.isAnyOf(['container']);
const isControl = InterfaceElement.isAnyOf(['control']);
const isAbsent = AutomationError.hasReason('absent');
const isCopied = Schema.is(Action.Copied);
const locatorOf = (element: Node['element']): Option.Option<Locator> => ('locator' in element ? Option.some(element.locator) : Option.none());
const ownerOf = <A>({ containers }: { readonly containers: Array.NonEmptyReadonlyArray<A> }) => Array.lastNonEmpty(containers);
const inMenu = (node: Node) => ownerOf<Pick<Container, 'kind'>>(node).kind === 'menu';
const only = <A>(items: readonly A[]) => Option.map(Option.liftPredicate(items, Predicate.isTupleOf(1)), Array.headNonEmpty);
const firstOf = <A>(tiers: readonly (() => readonly A[])[]) =>
    Option.getOrElse(
        Array.findFirst(tiers, (tier) => Option.liftPredicate(tier(), Array.isReadonlyArrayNonEmpty)),
        Array.empty<A>,
    );

// --- [NAMES]

const label = flow(Option.fromUndefinedOr<string | undefined>, Option.map(flow(String.replaceAll(/\s+/gv, ' '), String.trim, String.replace(/ ?[:：]$/v, ''))), Option.filter(String.isNonEmpty));
const captionOf = ({ kind, title, ref }: Pick<Container, 'kind'> & { readonly title?: string | undefined; readonly ref?: Ref }) => [kind, ...Option.toArray(label(title)), ...Array.fromNullishOr(ref)].join(' ');
const texts = ({ name, element }: Node) => {
    const { help, labels = [], value, valueDescription } = { labels: undefined, value: undefined, valueDescription: undefined, ...element };
    const scalar = Predicate.hasProperty(value, 'value') ? value.value : value;
    return [...Option.toArray(name), ...(Predicate.isString(scalar) ? [scalar] : []), ...Array.fromNullishOr(valueDescription), ...Array.fromNullishOr(help), ...labels];
};
const rankNodes = SearchMatcher.default.rank({ fields: { text: { value: texts, initials: false } } });
const rankStarts = SearchMatcher.default.rank({ fields: { text: { value: texts, bound: 'start', initials: false } } });
const rankNames = SearchMatcher.default.rank({ fields: { name: { value: ({ name }: Node) => Option.toArray(name), initials: false } } });

// --- [PATHS]

const labelPath = (above: readonly string[], name: Option.Option<string>) => ({ above, name, path: Option.liftPredicate([...above, ...Option.toArray(name)].join(' > '), String.isNonEmpty) });
const endsWithTitle = (trail: readonly string[], title: Option.Option<string>) => Option.exists(Option.all([title, Array.last(trail)]), ([text, previous]) => SearchMatcher.default.equivalence(previous, text));
const parsePath = (segments: readonly string[]) => {
    const tests = Array.dropRight(segments, 1).map((segment) => SearchMatcher.default.containsWords(segment));
    return { last: segments.at(-1) ?? '', descendsFrom: (above: readonly string[]) => above.reduce((index, segment) => (tests[index]?.(segment) === true ? index + 1 : index), 0) === tests.length };
};
const naming = <A extends Node>(nodes: readonly A[], { last, descendsFrom }: ReturnType<typeof parsePath>) =>
    [(name: string) => SearchMatcher.default.equivalence(name, last), SearchMatcher.default.containsWords(last)].map((test) => () => nodes.filter(({ above, name }) => Option.exists(name, test) && descendsFrom(above)));
const lineage = (controls: Entry['controls'], control: Option.Option<string>, visited: HashSet.HashSet<string>): readonly string[] =>
    Option.match(
        Option.flatMap(
            Option.filter(control, (locator) => !HashSet.has(visited, locator)),
            (locator) => Option.map(Record.get(controls, locator), (entry) => ({ ...entry, locator })),
        ),
        { onNone: Array.empty<string>, onSome: ({ locator, parent, section, label: controlLabel }) => [...lineage(controls, parent, HashSet.add(visited, locator)), ...Option.toArray(section), ...Option.toArray(Option.flatMap(controlLabel, ({ text }) => label(text)))] },
    );

// --- [ELEMENTS]

const descend = (elements: readonly InterfaceElement[]): readonly InterfaceElement[] => elements.flatMap((element) => [element, ...descend(element.children)]);
const addressed = (element: InterfaceElement) => [element.ref, ...Array.fromNullishOr(element._tag === 'control' ? element.opens : undefined)];
const isShort = (element: Container | Control): boolean => (element._tag === 'container' ? element.truncated || descend(element.children).filter(isControl).some(isShort) : element.kind === 'collection' && (element.total ?? 0) > InterfaceOutline.rows(element));
const textOf = InterfaceElement.match({ container: ({ title }) => title, control: ({ kind, value, label: controlLabel }): string | undefined => Option.getOrElse(kind === 'label' ? InterfaceElement.textOf(value) : Option.none(), () => controlLabel?.text), option: ({ label: optionLabel }) => optionLabel });
const flatten = (elements: readonly InterfaceElement[], above: readonly string[], containers: readonly Container[]): readonly Live[] =>
    elements.flatMap((element) => {
        const traced = labelPath(element._tag === 'control' && element.section !== undefined ? [...above, element.section] : above, label(textOf(element)));
        const ownContainers = isContainer(element) ? [...containers, element] : containers;
        const below = flatten(element.children, [...traced.above, ...Option.toArray(traced.name)], ownContainers);
        return Array.isReadonlyArrayNonEmpty(ownContainers) ? [{ ...traced, live: true, element, containers: ownContainers }, ...below] : below;
    });
const withoutOpenedMenus = (matched: readonly Node[]) => {
    const openers = matched.filter(InterfaceOutline.isMenuOpener);
    const isOpened = (node: Live) => openers.some((opener) => opener.element.opens === node.element.ref || (node.containers.at(-2)?.ref === ownerOf(opener).ref && endsWithTitle(Option.toArray(opener.name), node.name)));
    return matched.filter((node) => !(node.live && isContainer(node.element) && inMenu(node) && isOpened(node)));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceOutline };
