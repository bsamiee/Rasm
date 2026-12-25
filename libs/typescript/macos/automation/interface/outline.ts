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

class InterfaceOutline extends Data.Class<{
    readonly instance: Instance['instance'];
    readonly sequence: number;
    readonly pointer: InterfaceTree['pointer'];
    readonly containers: ReturnType<typeof InterfaceTree.flatten>;
    readonly map: InterfaceMap;
    readonly containerReads: HashMap.HashMap<Ref, { readonly sequence: number; readonly whole: boolean }>;
    readonly staleNodes: HashMap.HashMap<Ref, { readonly node: Live; readonly closeFacts: Option.Option<readonly string[]> }>;
    readonly sourcePaths: HashMap.HashMap<Ref, typeof InterfaceDescription.LocatorPath.Type>;
    readonly rowsReadAt: HashMap.HashMap<Ref, number>;
    readonly interned: HashMap.HashMap<Locator, Ref>;
}> {
    static readonly Kinds = { isWindow: Schema.is(ContainerKind.pick(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt'])), isMenu: Schema.is(ContainerKind.pick(['menuBar', 'menu'])), isTransient: Schema.is(ContainerKind.pick(['menuBar', 'menu', 'statusItem'])) };
    static readonly make = ({ instance, tree = { sequence: 0, elements: [] }, map = InterfaceMap.empty }: { readonly instance: Instance['instance']; readonly tree?: InterfaceTree | undefined; readonly map?: InterfaceMap | undefined }) =>
        new InterfaceOutline({ instance, map, sequence: 0, pointer: undefined, containers: [], containerReads: HashMap.empty(), staleNodes: HashMap.empty(), sourcePaths: HashMap.empty(), rowsReadAt: HashMap.empty(), interned: HashMap.empty() }).merge(tree, { _tag: 'application' });
    static readonly isMenuOpener = (node: Node): node is Live & { readonly element: Control } => node.live && node.element._tag === 'control' && ((node.element.kind !== 'choice' && node.element.opens !== undefined) || (node.element.opensPopup === true && InterfaceOutline.Kinds.isMenu(ownerOf(node).kind)));

    static readonly rows = (collection: InterfaceElement) => Array.countBy(collection.children, (child) => child._tag === 'control' && child.kind === 'row');
    static readonly segments = (path: string) => String.split(path, '>').map(String.trim).filter(String.isNonEmpty);

    // --- [VIEWS]

    static readonly #shown = Function.memoize(({ tree, staleNodes }: InterfaceOutline) => {
        const shown = flatten(tree.elements, [], []);
        const carried = Array.fromIterable(HashMap.values(staleNodes)).flatMap(({ node, closeFacts }) => (Option.isNone(closeFacts) ? [node] : []));
        const nodes = [...shown, ...carried];
        return {
            nodes,
            byRef: new Map([...shown.flatMap((node) => (node.element._tag === 'control' && node.element.opens !== undefined ? [[node.element.opens, node] as const] : [])), ...[...carried, ...shown].map((node) => [node.element.ref, node] as const)]),
            located: Map.groupBy(nodes, ({ element }) => (element._tag === 'option' ? undefined : element.locator)),
        };
    });
    static readonly #remembered = Function.memoize((outline: InterfaceOutline) => {
        const { containers } = outline.map;
        const { located } = InterfaceOutline.#shown(outline);
        const trailOf = (locator: Locator, seen: HashSet.HashSet<string>): readonly string[] =>
            Option.match(Record.get(containers, locator), {
                onNone: Array.empty<string>,
                onSome: ({ container: { openers, title } }) => {
                    const by = Array.findFirst(
                        Array.sortWith(openers, ({ stats }) => stats.first, DateTime.Order),
                        (opener) => !HashSet.has(seen, opener.container),
                    );
                    const above = Option.match(by, { onNone: Array.empty<string>, onSome: ({ container, control }) => [...trailOf(container, HashSet.add(seen, container)), ...lineage(containers[container]?.controls ?? {}, Option.some(control), HashSet.empty())] });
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
                ...Array.sortWith(current, ([, { stats }]) => stats.first, DateTime.Order).map(([at, { parent, section, help, labels, value, ...control }]): Remembered => ({
                    ...labelPath(
                        [...trail, ...lineage(controls, parent, HashSet.make(at)), ...Option.toArray(section)],
                        Option.flatMap(control.label, ({ text }) => label(text)),
                    ),
                    live: false,
                    element: { _tag: 'control', locator: at, kind: control.kind, help: Option.getOrUndefined(help), labels: Option.getOrUndefined(labels), value: Option.getOrUndefined(value) },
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
            under: Map.groupBy(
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
        return InterfaceOutline.#shown(this).nodes;
    }

    get(ref: Ref): Option.Option<Live> {
        return Option.fromUndefinedOr(InterfaceOutline.#shown(this).byRef.get(ref));
    }

    isOpen(ref: Ref) {
        return Option.exists(this.get(ref), ({ element }) => element.ref === ref);
    }

    locate(locator: Locator): readonly Node[] {
        return InterfaceOutline.#shown(this).located.get(locator) ?? Array.fromNullishOr(InterfaceOutline.#remembered(this).located.get(locator));
    }

    recall(within?: Locator): readonly Remembered[] {
        const { nodes, under } = InterfaceOutline.#remembered(this);
        return within === undefined ? nodes : (under.get(within) ?? []);
    }

    region(at: Ref | readonly [x: number, y: number, ...rest: number[]], windows: readonly number[]) {
        const isMeant = (ref: Ref, [[left, top], [width, height]]: typeof InterfaceElement.Frame.Type) => (Predicate.isNumber(at) ? ref === at && width > 0 && height > 0 : at[0] >= left && at[0] < left + width && at[1] >= top && at[1] < top + height);
        const regions = this.nodes.flatMap(({ element, containers }) => {
            const { ref } = element;
            const window = containers.findLast((each) => each.window !== undefined)?.window;
            const isShown = !HashMap.has(this.staleNodes, ref) && (window === undefined || Array.isReadonlyArrayEmpty(windows) || windows.includes(window));
            const frame = Option.fromUndefinedOr(isShown && element._tag === 'control' && element.kind === 'region' ? element.frame : undefined);
            return Option.toArray(Option.all({ locator: HashMap.get(this.sourcePaths, ref), frame: Option.filter(frame, (area) => isMeant(ref, area)) })).map(({ locator, frame: [[left, top], [width, height]] }) => ({ locator, center: [left + width / 2, top + height / 2] as const, window }));
        });
        return only(regions);
    }

    partialCollections(): readonly Control[] {
        const isFilled = (ref: Ref) => HashMap.has(this.staleNodes, ref) || Option.exists(HashMap.get(this.rowsReadAt, ref), Number.isGreaterThanOrEqualTo(this.sequence));
        return this.nodes.flatMap(({ element }) => (element._tag === 'control' && element.kind === 'collection' && (element.total ?? 0) > InterfaceOutline.rows(element) && !isFilled(element.ref) ? [element] : []));
    }

    // --- [SEARCH]

    find({ query = '', kind, among = [...this.nodes, ...this.recall()] }: { readonly query?: string | undefined; readonly kind?: Control['kind'] | undefined; readonly among?: readonly Node[] | undefined }) {
        const { last, descendsFrom } = parsePath(InterfaceOutline.segments(query));
        const folded = SearchMatcher.default.fold(last);
        const kept = among.filter(({ above, element }) => descendsFrom(above) && (kind === undefined || ('kind' in element && element.kind === kind)));
        const ranked = rankNodes(kept, last);
        const holding = [SearchMatcher.default.containsWords(last), (text: string) => SearchMatcher.default.fold(text).includes(folded)].map((test) => () => ranked.filter(({ item }) => texts(item).some(test)));
        return Array.sortWith(firstOf([...holding, () => rankStarts(kept, last)]).map(Struct.get('item')), ({ live }) => live, Order.flip(Order.Boolean));
    }

    resolve(at: Ref | string): Result.Result<Node, Refusal> {
        return Predicate.isNumber(at) ? this.#resolveRef(at) : this.#resolvePath(at);
    }

    unreadOpener(segments: readonly string[]) {
        const matched = firstOf(naming(this.nodes.filter(InterfaceOutline.isMenuOpener), segments));
        const outermost = segments.length === 1 ? matched.filter(({ above }) => Array.isReadonlyArrayEmpty(above)) : [];
        return Option.filter(only(Array.isReadonlyArrayNonEmpty(outermost) ? outermost : matched), ({ element: { opens } }) => {
            const opened = Option.flatMap(Option.fromUndefinedOr(opens), (ref) => this.get(ref));
            return !Option.exists(opened, ({ element }) => element.ref === opens && Array.isReadonlyArrayNonEmpty(element.children) && (element._tag !== 'container' || !element.truncated));
        });
    }

    #resolveRef(ref: Ref): Result.Result<Node, Refusal> {
        const closedNode = Option.map(
            Option.filter(HashMap.get(this.staleNodes, ref), ({ closeFacts }) => Option.isSome(closeFacts)),
            Struct.get('node'),
        );
        const interned = Option.map(
            HashMap.findFirst(this.interned, (each) => each === ref),
            ([locator]) => locator,
        );
        const locator = Option.match(closedNode, { onNone: () => interned, onSome: ({ element }) => (element._tag === 'option' ? Option.none() : Option.some(element.locator)) });
        return Result.fromOption(
            Option.orElse(this.get(ref), () => Option.flatMap(locator, (at): Option.Option<Node> => Array.head(this.locate(at)))),
            () => Option.match(closedNode, { onNone: () => AutomationError.of({ _tag: 'absent' }, `reference ${ref}`, { values: ['in no read of this handle'] }), onSome: (node) => this.#refuse(`${ref}`, [node]) }),
        );
    }

    #resolvePath(at: string): Result.Result<Node, Refusal> {
        const { nodes } = this;
        const { nodes: recalled, paths } = InterfaceOutline.#remembered(this);
        const segments = InterfaceOutline.segments(at);
        const { last, descendsFrom } = parsePath(segments);
        const stored = () => {
            const exact = Array.fromNullishOr(paths.get(at));
            const ambiguous = Array.isReadonlyArrayEmpty(exact) ? [] : recalled.filter(({ above, name }) => [...above, ...Option.toArray(name)].join(' > ') === at);
            const reachable = Array.findFirst([...exact, ...ambiguous], (node) => Result.isSuccess(this.openers(node)));
            return Option.match(reachable, { onNone: () => exact, onSome: Array.of });
        };
        const sectioned = () => {
            const owners = nodes.filter(({ element, above }) => element._tag === 'control' && element.section !== undefined && SearchMatcher.default.equivalence(element.section, last) && descendsFrom(Array.dropRight(above, 1)));
            return Array.dedupe(owners.map((each) => ownerOf(each).ref)).flatMap((ref) => Option.toArray(this.get(ref)));
        };
        const matched = withoutOpenedMenus(firstOf<Node>([() => nodes.filter(({ path }) => Option.exists(path, (written) => SearchMatcher.default.equivalence(written, at))), stored, ...naming(nodes, segments), sectioned, ...naming(recalled, segments)]));
        return Result.fromOption(only(matched), () => {
            const near = Array.isReadonlyArrayEmpty(matched) ? rankNames([...nodes, ...recalled], last).map(Struct.get('item')) : matched;
            const candidates = near.map((node) => [...(node.live ? [node.element.ref] : []), ...Option.toArray(node.path)].join(' '));
            return SearchError.from({ _tag: Array.isReadonlyArrayEmpty(matched) ? 'Missing' : 'Ambiguous' }, 'control, option, or container', { query: at, candidates })();
        });
    }

    #open(node: Node): readonly Container[] {
        return (InterfaceOutline.#shown(this).located.get(ownerOf<Container | Owner>(node).locator) ?? []).map(Struct.get('element')).filter(isContainer);
    }

    #refuse(subject: string, nodes: readonly Node[]) {
        const isOpen = nodes.every((node) => Array.isReadonlyArrayNonEmpty(this.#open(node)));
        const values = nodes.flatMap((node) => {
            const owner = ownerOf<Container | Owner>(node);
            const closedFacts = Array.findFirst(HashMap.values(this.staleNodes), ({ node: { element }, closeFacts }) => (element._tag === 'container' && element.locator === owner.locator ? Option.map(closeFacts, (facts) => [captionOf(element), ...facts]) : Option.none()));
            return isOpen ? this.#open(node).map(captionOf) : Option.getOrElse(closedFacts, () => [captionOf(owner)]);
        });
        return AutomationError.of({ _tag: isOpen ? 'absent' : 'notOpen' }, subject, { values: Array.dedupe(values) });
    }

    // --- [ACTING]

    openers(wanted: Node): Result.Result<readonly Node[], Refusal> {
        const openersOf = (node: Node) => (node.live || Array.isReadonlyArrayNonEmpty(this.#open(node)) ? [] : Array.dedupe(ownerOf(node).openers.map(Struct.get('control'))));
        const start: Route = [wanted];
        const routes = Array.unfold({ level: [start], located: HashMap.empty<Locator, readonly Node[]>() }, ({ level, located }) => {
            const [known, extended] = Array.mapAccum(level, located, (earlier, route) => {
                const controls = openersOf(route[0]);
                const found = controls.filter((control) => !HashMap.has(earlier, control)).map((control) => [control, this.locate(control)] as const);
                const now = HashMap.setMany(earlier, found);
                return [now, { route, next: found.flatMap(([, nodes]) => nodes), isEnd: controls.every((control) => Array.isReadonlyArrayEmpty(HashMap.getUnsafe(now, control))) }];
            });
            const following = { level: extended.flatMap(({ route, next }) => next.map((node): Route => [node, ...route])), located: known };
            return Option.as(Option.liftPredicate(level, Array.isReadonlyArrayNonEmpty), [extended, following] as const);
        }).flat();

        // --- [CHOICE]

        const [shown, unshown] = Array.partition(routes, ({ route, isEnd }) => (route[0].live || Option.exists(only(this.#open(route[0])), Struct.get('truncated')) ? Result.succeed(route) : Result.fail({ node: route[0], route, isEnd })));
        const ended = unshown.filter(Struct.get('isEnd'));
        const isAlone = ([node]: Route) => node === wanted || !('locator' in node.element) || this.locate(node.element.locator).length === 1;
        const nearest = Array.findFirst([...shown, ...ended.flatMap(({ node, route }) => (inMenu(node) ? [route] : []))], isAlone);
        const rivals = [...shown.flatMap(([node]) => Option.toArray(node.path)), ...ended.flatMap(({ node }) => (this.#open(node).length > 1 ? this.#open(node).map(captionOf) : []))];
        const subject = Option.getOrElse(wanted.path, () => (wanted.live ? `${wanted.element.ref}` : wanted.element.kind));
        return Result.map(
            Result.fromOption(nearest, () => (Array.isReadonlyArrayNonEmpty(rivals) ? SearchError.from({ _tag: 'Ambiguous' }, `item reaching ${subject}`, { candidates: rivals })() : this.#refuse(subject, (Array.isReadonlyArrayEmpty(ended) ? unshown : ended).map(Struct.get('node'))))),
            (route) => Array.window(route, 2).flatMap(([node, next]) => (inMenu(next) ? [] : [node])),
        );
    }

    press<E = never, R = never>(at: Node | Ref | string, { intern = () => Effect.succeed(HashMap.empty()), through, ...pressed }: Press & { readonly through?: Press['from'] | undefined; readonly intern?: (locators: readonly Locator[]) => Effect.Effect<InterfaceOutline['interned'], E, R> } = {}) {
        return Effect.gen({ self: this }, function* () {
            const resolved = Predicate.isObject(at) ? Result.succeed(at) : this.resolve(at);
            const wanted = yield* Effect.fromResult(Result.orElse(resolved, (refusal) => (Predicate.isNumber(at) && refusal.reason._tag === 'absent' ? Result.succeed(at) : Result.fail(refusal))));
            const openers = Predicate.isNumber(wanted) ? [] : yield* Effect.fromResult(this.openers(wanted));
            const refs = yield* intern(Array.dedupe([...openers, wanted].flatMap((each) => (Predicate.isNumber(each) || each.live ? [] : [each.element.locator]))));
            const refOf = Match.type<Node | Ref>().pipe(
                Match.when(Predicate.isNumber, Option.some<Ref>),
                Match.when({ live: true }, ({ element }) => Option.some(element.ref)),
                Match.orElse(({ element }) => HashMap.get(refs, element.locator)),
            );
            const plan = (each: Node | Ref, options: Press) => {
                const { to } = options;
                const isPlain = through === undefined && options.action === undefined && options.from === undefined;
                const address = isPlain && !Predicate.isNumber(each) && each.element._tag === 'control' ? Option.some({ container: ownerOf<Container | Owner>(each).locator, control: each.element.locator }) : Option.none();
                const passed = Option.flatMap(address, (control) => this.map.route(control));
                return Option.map(refOf(each), (ref) => ({
                    ref,
                    step: Action.Step.cases.press.make({ ...options, at: ref, ...Option.getOrUndefined(Option.bindTo(passed, 'from')) }),
                    proving: Option.map(address, (control) => ({ at: control, from: Option.getOrElse(passed, () => 'accessibility' as const) })),
                    operation: isPlain && options.range === undefined && !isCopied(to) ? Option.map(HashMap.get(this.sourcePaths, ref), (locator) => ({ _tag: 'press' as const, locator, ...(to !== undefined && { to }) })) : Option.none(),
                }));
            };
            const steps = Option.all(
                Array.append(
                    openers.map((each) => plan(each, {})),
                    plan(wanted, pressed),
                ),
            );
            return yield* Effect.fromOption(steps, () => AutomationError.of({ _tag: 'absent' }, Predicate.isObject(at) ? Option.getOrElse(at.path, () => at.element._tag) : `${at}`, { values: ['no reference from the server'] }));
        });
    }

    // --- [TRANSITIONS]

    markRowsRead(refs: readonly Ref[]) {
        return new InterfaceOutline({
            ...this,
            rowsReadAt: HashMap.setMany(
                this.rowsReadAt,
                Array.map(refs, (ref) => [ref, this.sequence] as const),
            ),
        });
    }

    narrow(elements: readonly InterfaceElement[]) {
        return new InterfaceOutline({ ...this, containers: InterfaceTree.flatten(elements), staleNodes: HashMap.empty() });
    }

    close({ sequence, ref, facts }: { readonly sequence: number; readonly ref: Ref; readonly facts: readonly string[] }): InterfaceOutline {
        return Option.isSome(this.get(ref)) || HashMap.has(this.staleNodes, ref) ? this.merge({ sequence, elements: [] }, { _tag: 'closed', ref, facts }) : this;
    }

    merge(
        newTree: InterfaceTree,
        cause: typeof InterfaceTree.Scope.Type | { readonly _tag: 'closed'; readonly ref: Ref; readonly facts: readonly string[] },
        { map = this.map, sourcePaths = HashMap.empty() }: { readonly map?: InterfaceMap; readonly sourcePaths?: InterfaceOutline['sourcePaths'] } = {},
    ): InterfaceOutline {
        const isWhole = cause._tag === 'application';
        const [closed, facts] = cause._tag === 'closed' ? [cause.ref, cause.facts] : [undefined, []];
        const snapshotOf = (ref: Ref) => Option.getOrUndefined(HashMap.get(this.containerReads, ref));
        const isNewer = (ref: Ref) => (snapshotOf(ref)?.sequence ?? 0) > newTree.sequence;
        const openerOwner = cause._tag === 'menu' ? Option.getOrUndefined(Option.map(this.get(cause.ref), (opener) => ownerOf(opener).ref)) : undefined;

        // --- [CONTAINERS]

        const earlier = new Map(this.containers.map((each) => [each.ref, each]));
        const fresh = new Map(
            InterfaceTree.flatten(newTree.elements)
                .filter(({ ref, parent }) => !isNewer(ref) && (parent === undefined || !isNewer(parent) || earlier.has(ref)))
                .map((each) => [each.ref, { ...each, parent: each.parent ?? (earlier.get(each.ref) ?? { parent: openerOwner }).parent }]),
        );
        const gone = new Set([...earlier.keys()].filter((ref) => !fresh.has(ref) && !isNewer(ref) && (ref === closed || (isWhole && snapshotOf(ref)?.whole === true))));
        const nearestOpen = (ref: Ref | undefined): Ref | undefined => (ref !== undefined && gone.has(ref) ? nearestOpen(earlier.get(ref)?.parent) : ref);

        // --- [ELEMENTS]

        const elements = descend(newTree.elements);
        const present = new Set(elements.map(Struct.get('ref')));
        const shownLocators = new Set(elements.flatMap((element) => (element._tag === 'option' ? [] : [element.locator])));
        const [complete, short] = Array.partition([...fresh.values()], (each) => (isShort(each) ? Result.fail(each.ref) : Result.succeed(each.locator)));
        const missingNodes = this.nodes.flatMap((node) => {
            const { ref } = ownerOf(node);
            const closeFacts = short.includes(ref) ? Option.none() : Option.some(gone.has(ref) ? facts : []);
            return !present.has(node.element.ref) && (gone.has(ref) || fresh.has(ref)) ? [[node.element.ref, { node, closeFacts }] as const] : [];
        });
        const stillStale = HashMap.filter(this.staleNodes, ({ node, closeFacts }) => Option.isNone(closeFacts) || !complete.includes(ownerOf(node).locator) || (node.element._tag !== 'option' && shownLocators.has(node.element.locator)));
        return new InterfaceOutline({
            ...this,
            map,
            sequence: Number.max(this.sequence, newTree.sequence),
            pointer: isWhole && newTree.sequence >= this.sequence ? newTree.pointer : this.pointer,
            containers: [...fresh.values(), ...this.containers.filter(({ ref }) => !fresh.has(ref) && !gone.has(ref))].map((each) => ({ ...each, parent: nearestOpen(each.parent) })),
            containerReads: HashMap.setMany(
                this.containerReads,
                [...fresh.keys(), ...gone].map((ref) => [ref, { sequence: newTree.sequence, whole: isWhole || snapshotOf(ref)?.whole === true }] as const),
            ),
            staleNodes: stillStale.pipe(
                HashMap.map((each) => (Option.isSome(each.closeFacts) && ownerOf(each.node).ref === closed ? { ...each, closeFacts: Option.some(facts) } : each)),
                HashMap.setMany(missingNodes),
                HashMap.removeMany(present),
            ),
            sourcePaths: HashMap.union(this.sourcePaths, sourcePaths),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isContainer = InterfaceElement.isAnyOf(['container']);
const isCopied = Schema.is(Action.Copied);
const ownerOf = <A>({ containers }: { readonly containers: Array.NonEmptyReadonlyArray<A> }) => Array.lastNonEmpty(containers);
const inMenu = (node: Node) => ownerOf<Pick<Container, 'kind'>>(node).kind === 'menu';
const only = <A>(found: readonly A[]) => Option.map(Option.liftPredicate(found, Predicate.isTupleOf(1)), Array.headNonEmpty);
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
    return { last: segments.at(-1) ?? '', descendsFrom: (above: readonly string[]) => Array.isReadonlyArrayEmpty(above.reduce((left, segment) => (left[0]?.(segment) === true ? Array.drop(left, 1) : left), tests)) };
};
const naming = <A extends Node>(nodes: readonly A[], segments: readonly string[]) => {
    const { last, descendsFrom } = parsePath(segments);
    return [(name: string) => SearchMatcher.default.equivalence(name, last), SearchMatcher.default.containsWords(last)].map((test) => () => nodes.filter(({ above, name }) => Option.exists(name, test) && descendsFrom(above)));
};
const lineage = (controls: Entry['controls'], at: Option.Option<string>, seen: HashSet.HashSet<string>): readonly string[] =>
    Option.match(
        Option.flatMap(
            Option.filter(at, (locator) => !HashSet.has(seen, locator)),
            (locator) => Option.map(Record.get(controls, locator), (control) => ({ ...control, locator })),
        ),
        { onNone: Array.empty<string>, onSome: ({ locator, parent, section, label: named }) => [...lineage(controls, parent, HashSet.add(seen, locator)), ...Option.toArray(section), ...Option.toArray(Option.flatMap(named, ({ text }) => label(text)))] },
    );

// --- [ELEMENTS]

const descend = (elements: readonly InterfaceElement[]): readonly InterfaceElement[] => elements.flatMap((element) => [element, ...descend(element.children)]);
const isShort = ({ truncated, children }: Pick<Container, 'truncated' | 'children'>) => {
    const controls = descend(children).filter(InterfaceElement.isAnyOf(['control']));
    return truncated || Number.sumAll(controls.map(({ kind, total = 0 }) => (kind === 'collection' ? total : 0))) > Array.countBy(controls, ({ kind }) => kind === 'row');
};
const textOf = InterfaceElement.match({ container: ({ title }) => title, control: ({ kind, value, label: named }) => (kind === 'label' && value?._tag === 'text' ? value.value : named?.text), option: ({ label: named }) => named });
const flatten = (elements: readonly InterfaceElement[], above: readonly string[], containers: readonly Container[]): readonly Live[] =>
    elements.flatMap((element) => {
        const traced = labelPath(element._tag === 'control' && element.section !== undefined ? [...above, element.section] : above, label(textOf(element)));
        const within = isContainer(element) ? [...containers, element] : containers;
        const below = flatten(element.children, [...traced.above, ...Option.toArray(traced.name)], within);
        return Array.isReadonlyArrayNonEmpty(within) ? [{ ...traced, live: true, element, containers: within }, ...below] : below;
    });
const withoutOpenedMenus = (matched: readonly Node[]) => {
    const openers = matched.filter(InterfaceOutline.isMenuOpener);
    const isOpened = (node: Live) => openers.some((opener) => opener.element.opens === node.element.ref || (node.containers.at(-2)?.ref === ownerOf(opener).ref && endsWithTitle(Option.toArray(opener.name), node.name)));
    return matched.filter((node) => !node.live || node.element._tag !== 'container' || node.element.kind !== 'menu' || !isOpened(node));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceOutline };
