import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { InterfaceElement } from '@rasm/macos-automation/interface/element';
import type { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import type { Handle } from '@rasm/mcp/handle';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, type Duration, Effect, Function, HashMap, Match, Option, Predicate, Queue, Record, Ref, Result, Schema, type Scope, Stream, Struct, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import type { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { diagnostics } from '#/handlers/diagnostics';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type InspectParameters = Tool.Parameters<(typeof AutomationTools)['tools']['inspect']>;
type TreeParameters = Predicate.Refinement.Out<typeof AutomationTools.isSemanticRead>;
type Node = Parameters<InterfaceOutline['openers']>[0];
interface ReadAfterEvent {
    readonly read: InterfaceOutline;
    readonly event: Option.Option<InstanceEvent>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const sameElements = Schema.toEquivalence(InterfaceTree.mapFields(Struct.omit(['sequence'])));
const sameState = Option.makeEquivalence(Schema.toEquivalence(Instance.State));

const inspectionRoot = (target: ApplicationInterface, address: InspectParameters['in']) => {
    const { cases } = InterfaceQuery.fields.root.schema;
    const pathRoot = Effect.fnUntraced(function* (path: string) {
        const { node, outline } = yield* target.resolveVisible(path);
        return yield* HashMap.has(outline.sourcePaths, node.element.ref) ? AutomationToolsError.of({ _tag: 'Unsupported', capability: 'nativeElement' }, path) : Effect.succeed(cases.element.make({ ref: node.element.ref }));
    });
    return Match.value(address).pipe(
        Match.when(Predicate.isUndefined, () => Effect.succeed(cases.application.make({}))),
        Match.when(Predicate.isString, pathRoot),
        Match.orElse((ref) => Effect.succeed(Predicate.isNumber(ref) || !('_tag' in ref) ? cases.element.make({ ref }) : ref)),
    );
};

const showInspection = Effect.fnUntraced(function* ({ xml, ...capture }: typeof InterfaceQuery.Results.fields.inspection.schema.Type) {
    yield* Option.fromUndefinedOr(xml).pipe(
        Option.map((text) =>
            ToolCall.use(({ addContent }) => {
                const uri = `urn:uuid:${capture.root.session}#${capture.root.slot}`;
                return addContent(McpSchema.EmbeddedResource.make({ resource: McpSchema.TextResourceContents.make({ uri, mimeType: 'application/xml', text }) }));
            }),
        ),
        Effect.transposeOption,
    );
    return capture;
});

const inspectNative = Effect.fnUntraced(function* (target: ApplicationInterface, { in: address, at, space, query, parameterized, inspection }: InspectParameters) {
    const client = yield* AutomationClient;
    const { cases, guards } = InterfaceQuery.fields.root.schema;
    const selected = yield* at === undefined ? inspectionRoot(target, address) : Effect.succeed(cases.point.make({ at }));
    const position = Option.fromUndefinedOr(parameterized).pipe(Option.filter((read) => 'at' in read));
    const locate = Effect.gen(function* () {
        const ref = selected._tag === 'element' ? selected.ref : undefined;
        const container = selected._tag === 'point' && !Predicate.isObjectKeyword(address) ? address : undefined;
        const owner = Predicate.isNumber(ref) && space !== 'screen' ? Option.getOrUndefined(Option.flatMap(yield* target.current(), (outline) => outline.get(ref))) : undefined;
        const window = guards.window(address) ? address.id : owner?.containers.findLast((each) => each.window !== undefined)?.window;
        const transform = yield* target.screenPointOf({ state: target.watched.state, container, window, space });
        const screenPoint = (input: typeof InterfaceElement.Point.Type) => Effect.fromResult(transform(input));
        const root = selected._tag === 'point' ? yield* Effect.map(screenPoint(selected.at), (hit) => cases.point.make({ at: hit.point, ...hit.window.pipe(Option.bindTo('window'), Option.getOrUndefined) })) : selected;
        const attribute = yield* Option.match(position, { onNone: () => Effect.succeed(parameterized), onSome: (read) => Effect.map(screenPoint(read.at), ({ point }) => ({ ...read, at: point })) });
        return { root, attribute };
    });
    const { root, attribute } = yield* locate.pipe(
        Effect.when(Effect.succeed(guards.point(selected) || Option.isSome(position))),
        Effect.map(Option.getOrElse(() => ({ root: selected, attribute: parameterized }))),
    );
    const projection = query ?? (attribute === undefined ? { inspection: inspection ?? {} } : { parameterized: attribute });
    const answer = yield* client.query({ instance: target.watched.instance, query: { root, ...projection } });
    const location = { ...Struct.pick(answer, ['visited', 'limits']), ...(root._tag === 'point' && Struct.omit(root, ['_tag'])) };
    return yield* Match.value(projection).pipe(
        Match.when(Predicate.hasProperty('inspection'), () => (answer.inspection === undefined ? AutomationError.of({ _tag: 'invalidReply' }, 'inspection') : Effect.map(showInspection(answer.inspection), (capture) => ({ inspection: { ...capture, ...location } })))),
        Match.when(Predicate.hasProperty('parameterized'), () => (answer.parameterized === undefined ? AutomationError.of({ _tag: 'invalidReply' }, 'parameterized') : Effect.succeed({ parameterized: { ...answer.parameterized, ...location } }))),
        Match.orElse(() => Effect.succeed({ query: { matches: answer.matches, ...location } })),
    );
});

// --- [WAITING]

const isShown = ({ tree }: InterfaceOutline) => tree.sequence > 0 || InterfaceOutline.contentContainers(tree).length > 0;
const awaitChange = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, bound: Duration.Duration) {
    const client = yield* AutomationClient;
    const { instance } = target.watched;
    const [latest, failure] = yield* Effect.all([Ref.make(Option.none<ReadAfterEvent>()), Ref.make(Option.none<AutomationError>())]);
    const attempt = (event: ReadAfterEvent['event']) =>
        target.read().pipe(
            Effect.map((read): ReadAfterEvent => ({ read, event })),
            Effect.tap((read) => Ref.set(latest, Option.some({ ...read, event: Option.none() }))),
            Effect.asSome,
            Effect.catchIf(AutomationError.hasReason('unanswered', 'unresponsive', 'circuitOpen'), (error) => Effect.as(Ref.set(failure, Option.some(error)), Option.none<ReadAfterEvent>())),
        );
    const isChanged = ({ read }: ReadAfterEvent) => Option.match(before, { onNone: () => isShown(read), onSome: (prior) => read.sequence > prior.sequence && !sameElements(read.tree, prior.tree) });
    const change = yield* Effect.gen(function* () {
        const empty = { event: Option.none<InstanceEvent>(), changed: false };
        const [wakes, pending] = yield* Effect.all([Queue.dropping<void>(1), Ref.make(empty)]);
        yield* Stream.merge(
            client.events.pipe(
                Stream.filter((event) => event.instance === instance && event.change._tag !== 'started'),
                Stream.map(Option.some),
            ),
            client.follow(instance).pipe(
                Stream.map(Option.map(Struct.get('state'))),
                Stream.changesWith(sameState),
                Stream.drop(1),
                Stream.map(() => Option.none<InstanceEvent>()),
            ),
        ).pipe(
            Stream.runForEach((wake) =>
                Ref.update(pending, ({ event, changed }) => ({
                    event: Option.orElse(
                        Option.filter(wake, (next) => !Option.exists(event, (previous) => previous.sequence > next.sequence)),
                        () => event,
                    ),
                    changed: changed || Option.isNone(wake),
                })).pipe(Effect.andThen(Queue.offer(wakes, undefined))),
            ),
            Effect.forkScoped({ startImmediately: true }),
        );
        const changes = Stream.fromQueue(wakes).pipe(
            Stream.mapEffect(() => Effect.all([Ref.getAndSet(pending, empty), Ref.get(latest)])),
            Stream.filterMap(([{ event, changed }, last]) => {
                const newer = Option.filter(event, ({ sequence }) => !Option.exists(last, (answer) => sequence <= answer.read.sequence));
                return Result.fromOption(
                    Option.liftPredicate(newer, (wake) => changed || Option.isSome(wake)),
                    Function.constVoid,
                );
            }),
        );
        return yield* Stream.concat(Stream.succeed(Option.none()), changes).pipe(Stream.mapEffect(attempt), Stream.filterMap(Result.fromOption(Function.constVoid)), Stream.filter(isChanged), Stream.runHead);
    }).pipe(Effect.scoped, Effect.timeoutOption(bound));
    const last = yield* Ref.get(latest);
    const error = yield* Ref.get(failure);
    return yield* Effect.fromOption(
        Option.orElse(Option.flatten(change), () => last),
        () => Option.getOrElse(error, () => AutomationError.of({ _tag: 'deadlineExpired' }, target.application.name)),
    );
});

// --- [SCOPES]

const scopeOf = (node: Node, page: Pick<typeof InterfaceTree.Scope.cases.rows.Type, 'from' | 'count'>) =>
    Match.value(node).pipe(
        Match.withReturnType<Option.Option<typeof InterfaceTree.Scope.Type>>(),
        Match.when({ live: true, element: { _tag: 'control', kind: 'collection' } }, ({ element: { ref } }) => Option.some({ _tag: 'rows', ref, ...page })),
        Match.when({ live: true, element: { _tag: 'control', kind: 'text' } }, ({ element: { ref } }) => Option.some({ _tag: 'text', ref })),
        Match.when(InterfaceOutline.isMenuOpener, ({ element: { ref } }) => Option.some({ _tag: 'menu', ref })),
        Match.when({ live: true }, ({ containers }) => Option.some({ _tag: 'container', ref: Array.lastNonEmpty(containers).ref })),
        Match.orElse(() => Option.none()),
    );
const isClosedOpener = (read: InterfaceOutline, node: Node) => node.live && node.element._tag === 'control' && node.element.opens !== undefined && !read.isOpen(node.element.opens);

const readCurrent = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, { in: container, from = 0, wait }: TreeParameters) {
    const { rows } = yield* AutomationTools.Limits;
    const currentNode = Option.gen(function* () {
        const outline = yield* wait === undefined ? before : Option.none();
        const node = yield* Option.flatMap(Option.fromUndefinedOr(container), (address) => Result.getSuccess(outline.resolve(address)));
        const reading = yield* node.live && !isClosedOpener(outline, node) ? scopeOf(node, { from, count: rows }) : Option.none();
        return { node, reading };
    });
    const answered = yield* currentNode.pipe(
        Option.map(({ node, reading }) =>
            target.read(reading).pipe(
                Effect.map((read) => (Array.isReadonlyArrayNonEmpty(read.tree.elements) ? Option.some({ read, event: Option.none<InstanceEvent>(), subject: Option.some(node), menu: Option.none<Node>(), reading: Option.some(reading), scopedOutline: Option.some(read) }) : Option.none())),
                Effect.catchIf(AutomationError.hasReason('notOpen', 'absent'), () => Effect.succeedNone),
            ),
        ),
        Effect.transposeOption,
    );
    return Option.flatten(answered);
});
const readWhole = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, { in: container, from = 0, wait }: TreeParameters) {
    const { rows } = yield* AutomationTools.Limits;
    const { read: outline, event } = yield* wait === undefined ? Effect.map(target.read(), (read): ReadAfterEvent => ({ read, event: Option.none() })) : awaitChange(target, before, wait);
    const read = yield* Predicate.isString(container) ? target.expand(outline, container) : Effect.succeed(outline);
    const subject = yield* Option.fromUndefinedOr(container).pipe(
        Result.transposeMapOption((address) => read.resolve(address)),
        Effect.fromResult,
    );
    const menu = Option.gen(function* () {
        const node = yield* Option.filter(subject, (each) => isClosedOpener(read, each));
        const { locator } = yield* 'locator' in node.element ? read.map.menu(node.element.locator) : Option.none();
        return yield* Array.findFirst(read.locate(locator), ({ live }) => !live);
    });
    const reading = Option.isNone(menu) ? Option.flatMap(subject, (node) => scopeOf(node, { from, count: rows })) : Option.none();
    const scopedOutline = yield* reading.pipe(
        Option.map((scope) => target.read(scope)),
        Effect.transposeOption,
    );
    return { read, event, subject, menu, reading, scopedOutline };
});

// --- [RESULTS]

const remember = Effect.fnUntraced(function* (target: ApplicationInterface, read: InterfaceOutline, nodes: readonly Extract<Node, { readonly live: false }>[]) {
    const refs = yield* target.intern(Array.dedupe(nodes.map(({ element: { locator } }) => locator)));
    const items = yield* Effect.forEach(nodes, ({ above, name, path, containers: [owner], element }) =>
        Effect.map(
            Effect.fromOption(HashMap.get(refs, element.locator), () =>
                AutomationToolsError.of(
                    { _tag: 'NotInterned' },
                    Option.getOrElse(path, () => element.kind),
                ),
            ),
            (ref) => {
                const label = Array.drop([...above, ...Option.toArray(name)], owner.trail.length);
                const containerPath = Option.firstSomeOf([Option.flatMap(Array.head(read.locate(owner.locator)), Struct.get('path')), Option.map(Option.liftPredicate(owner.trail, Array.isReadonlyArrayNonEmpty), Array.join(' > '))]);
                return { containerPath: Option.getOrElse(containerPath, () => owner.kind), item: { ref, kind: element.kind, ...(Array.isReadonlyArrayNonEmpty(label) && { label: label.join(' > ') }), ...(element.value !== undefined && { value: element.value }) } };
            },
        ),
    );
    return Array.groupBy(items, Struct.get('containerPath'));
});

const inspectTree = Effect.fnUntraced(function* (target: ApplicationInterface, parameters: TreeParameters) {
    const { from = 0, find, kind, unopened = false } = parameters;
    const isSearch = find !== undefined || kind !== undefined || unopened;
    const before = yield* target.current();
    const { read, event, subject, menu, reading, scopedOutline } = yield* Effect.flatMap(readCurrent(target, before, parameters), Option.match({ onSome: Effect.succeed, onNone: () => readWhole(target, before, parameters) }));
    const visibleOutline = scopedOutline.pipe(
        Option.filter(({ tree }) => Array.isReadonlyArrayNonEmpty(tree.elements)),
        Option.getOrElse(() => read),
    );
    const opened = reading.pipe(
        Option.filter(InterfaceTree.Scope.isAnyOf(['menu'])),
        Option.zipRight(scopedOutline),
        Option.flatMap((outline) => Option.flatMap(Array.head(outline.tree.elements), ({ ref }) => outline.get(ref))),
    );
    const focus = Option.firstSomeOf([menu, opened, subject]);
    const pages = yield* isSearch && Option.isNone(subject) && !unopened ? target.readRemainingRows() : Effect.succeed([]);
    const merged = Option.getOrElse(yield* target.current(), () => read);
    const descendants = (ref: typeof InterfaceElement.Ref.Type): readonly Node[] => Option.toArray(visibleOutline.get(ref)).flatMap((node) => [node, ...node.element.children.flatMap((child) => descendants(child.ref))]);
    const descendantNodes = Option.map(focus, (node) => (node.live ? Array.drop(descendants(node.element.ref), 1) : merged.recall(node.element.locator)));
    const searchedNodes = unopened ? Option.some(merged.map.unopened.flatMap(({ control }) => merged.locate(control))) : descendantNodes;
    const recalled = Option.match(focus, { onNone: Array.empty<Node>, onSome: (node) => (node.live ? [] : [node, ...merged.recall(node.element.locator)]) });
    const items = isSearch ? merged.find({ query: find, kind, among: Option.getOrUndefined(searchedNodes) }) : recalled;
    const [live, rememberedNodes] = Array.partition(items, (node) => (node.live ? Result.succeed(node.element) : Result.fail(node)));
    const remembered = yield* remember(target, merged, rememberedNodes);
    const root = Option.flatMap(focus, (node) => (node.live ? visibleOutline.get(node.element.ref) : Option.none()));
    const { cursor, tool } = read.tree.pointer ?? {};
    const cursorTools = cursor?._tag === 'custom' ? Option.toArray(read.map.toolsWithCursor(cursor.digest)).flatMap(Record.keys) : [];
    const next = Option.gen(function* () {
        const { ref, count } = yield* Option.filter(reading, InterfaceTree.Scope.isAnyOf(['rows']));
        const { element } = yield* (yield* scopedOutline).get(ref);
        const { total } = yield* Option.liftPredicate(element, InterfaceElement.isAnyOf(['control']));
        const listed = InterfaceOutline.rows(element);
        return yield* listed > 0 && (total === undefined ? listed >= count : total > from + listed) ? Option.some({ in: ref, from: from + listed }) : Option.none();
    });
    return {
        ...(!isSearch && Array.isReadonlyArrayEmpty(recalled) && { tree: Option.match(root, { onNone: () => visibleOutline.tree, onSome: ({ element }) => ({ ...visibleOutline.tree, elements: [element] }) }) }),
        ...((Array.isReadonlyArrayNonEmpty(live) || (isSearch && Array.isReadonlyArrayEmpty(rememberedNodes))) && { items: live.map((element) => ({ ...element, children: [] })) }),
        ...(Array.isReadonlyArrayNonEmpty(rememberedNodes) && { remembered: Record.map(remembered, Array.map(Struct.get('item'))) }),
        ...next.pipe(Option.bindTo('next'), Option.getOrUndefined),
        ...event.pipe(Option.map(Struct.get('change')), Option.bindTo('event'), Option.getOrUndefined),
        partialCollections: pages.filter(({ total, read: rows }) => total > Result.getOrElse(rows, () => 0)).map(({ read: rows, ...page }) => ({ ...page, read: Result.mapError(rows, AutomationError.classify) })),
        cursorTools: cursorTools.filter((name) => name !== tool),
    };
});

const inspectInterface = Effect.fnUntraced(function* (parameters: InspectParameters): Effect.fn.Return<Tool.Success<(typeof AutomationTools)['tools']['inspect']>, Error, AutomationClient | InterfaceMaps | Handle | Target | Scope.Scope> {
    const { current, hostState } = yield* Target;
    const target = yield* current;
    const result = yield* AutomationTools.isSemanticRead(parameters) ? inspectTree(target, parameters) : inspectNative(target, parameters);
    return { ...result, ...(yield* hostState([target.watched.instance])) };
}, Effect.scoped);

const inspect = (options: Parameters<typeof diagnostics>[0]) => {
    const report = diagnostics(options);
    return (parameters: InspectParameters) => UndefinedOr.match(parameters.diagnostics, { onUndefined: () => inspectInterface(parameters), onDefined: (request) => Effect.bindTo(report(request), 'diagnostics') });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspect };
