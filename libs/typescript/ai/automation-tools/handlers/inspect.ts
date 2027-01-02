import { Instance } from '@rasm/macos-automation/application/instance';
import type { InstanceEvent } from '@rasm/macos-automation/application/instance-event';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import type { InterfaceElement } from '@rasm/macos-automation/interface/element';
import type { InterfaceMaps } from '@rasm/macos-automation/interface/maps.node';
import { InterfaceOutline } from '@rasm/macos-automation/interface/outline';
import { InterfaceQuery } from '@rasm/macos-automation/interface/query';
import { InterfaceTree } from '@rasm/macos-automation/interface/tree';
import type { Handle } from '@rasm/mcp/handle';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, type Duration, Effect, HashMap, Match, Option, Predicate, Queue, Record, Ref, Result, Schema, type Scope, Stream, Struct, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { ApplicationInterface } from '#/application-interface';
import { AutomationToolsError } from '#/errors';
import { diagnostics } from '#/handlers/diagnostics';
import { references } from '#/references';
import { Target } from '#/target';
import { AutomationTools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type InspectParameters = Tool.Parameters<(typeof AutomationTools)['tools']['inspect']>;
type Parameter = typeof InterfaceQuery.Parameterized.cases.attribute.fields.parameter.Type;
type TreeParameters = Predicate.Refinement.Out<typeof AutomationTools.isSemanticRead>;
type Node = ReturnType<InterfaceOutline['find']>[number];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [QUERIES]

const inspectionRoot = (target: ApplicationInterface, address: InspectParameters['in']) => {
    const { cases } = InterfaceQuery.fields.root.schema;
    const pathRoot = Effect.fnUntraced(function* (path: string) {
        const { node, outline } = yield* target.resolveVisible(path);
        return yield* HashMap.has(outline.sourcePaths, node.element.ref) ? AutomationToolsError.of({ _tag: 'Unsupported', capability: 'nativeElement' }, path) : Effect.succeed(cases.element.make({ ref: node.element.ref }));
    });
    return Match.value(address).pipe(
        Match.when(Predicate.isUndefined, () => Effect.succeed(cases.application.make({}))),
        Match.when(Predicate.isString, pathRoot),
        Match.when(Predicate.isNumber, (number) => Effect.map(target.element(number), (ref) => cases.element.make({ ref }))),
        Match.orElse((ref) => Effect.succeed('_tag' in ref ? ref : cases.element.make({ ref }))),
    );
};

const resolveParameter = (target: ApplicationInterface, parameter: Parameter): Effect.Effect<Parameter, Error, AutomationClient | InterfaceMaps | Handle> =>
    Match.value(parameter).pipe(
        Match.tag('list', (list) =>
            Effect.map(
                Effect.forEach(list.values, (item) => resolveParameter(target, item)),
                (values) => ({ ...list, values }),
            ),
        ),
        Match.tag('element', (element) => (Predicate.isNumber(element.ref) ? Effect.map(target.element(element.ref), (ref) => ({ ...element, ref })) : Effect.succeed(element))),
        Match.orElse(Effect.succeed<Parameter>),
    );

const showInspection = Effect.fnUntraced(function* ({ xml, ...capture }: typeof InterfaceQuery.Results.fields.inspection.schema.Type) {
    const uri = `urn:uuid:${capture.root.session}#${capture.root.slot}`;
    yield* xml === undefined ? Effect.void : ToolCall.use(({ addContent }) => addContent(McpSchema.EmbeddedResource.make({ resource: McpSchema.TextResourceContents.make({ uri, mimeType: 'application/xml', text: xml }) })));
    return capture;
});

const inspectNative = Effect.fnUntraced(function* (target: ApplicationInterface, { in: address, at, space, query, parameterized, inspection }: InspectParameters) {
    const { cases, guards } = InterfaceQuery.fields.root.schema;
    const selected = yield* at === undefined ? inspectionRoot(target, address) : Effect.succeed(cases.point.make({ at }));
    const position = Option.fromUndefinedOr(parameterized).pipe(Option.filter((read) => 'at' in read));
    const locate = Effect.gen(function* () {
        const ref = selected._tag === 'element' ? selected.ref : undefined;
        const container = selected._tag === 'point' && !Predicate.isObjectKeyword(address) ? address : undefined;
        const owner = Predicate.isNumber(ref) && space !== 'screen' ? Option.getOrUndefined(Option.flatMap(yield* target.current(), (outline) => outline.get(ref))) : undefined;
        const window = guards.window(address) ? address.id : UndefinedOr.map(owner, InterfaceOutline.windowOf);
        const transform = yield* target.screenPointOf({ state: target.watched.state, container, window, space });
        const screenPoint = (input: typeof InterfaceElement.Point.Type) => Effect.fromResult(transform(input));
        const root = selected._tag === 'point' ? yield* Effect.map(screenPoint(selected.at), (hit) => cases.point.make({ at: hit.point, ...hit.window.pipe(Option.bindTo('window'), Option.getOrUndefined) })) : selected;
        const attribute = yield* Option.match(position, { onNone: () => Effect.succeed(parameterized), onSome: (read) => Effect.map(screenPoint(read.at), ({ point }) => ({ ...read, at: point })) });
        return { root, attribute };
    });
    const { root, attribute } = guards.point(selected) || Option.isSome(position) ? yield* locate : { root: selected, attribute: parameterized };
    const candidates = query?.candidates;
    const search = candidates?._tag === 'search' && Predicate.isNumber(candidates.start) ? { candidates: { ...candidates, start: yield* target.element(candidates.start) } } : {};
    const resolved = attribute?._tag === 'attribute' ? { ...attribute, parameter: yield* resolveParameter(target, attribute.parameter) } : attribute;
    const read = resolved === undefined ? { inspection: inspection ?? {} } : { parameterized: resolved };
    const projection = query === undefined ? read : { ...query, ...search };
    const answer = yield* target.request((client) => client.query({ instance: target.watched.instance, query: { root, ...projection } }));
    const location = { ...Struct.pick(answer, ['visited', 'limits']), ...(root._tag === 'point' && Struct.omit(root, ['_tag'])) };
    return yield* Match.value({ inspection: 'inspection' in projection, parameterized: 'parameterized' in projection }).pipe(
        Match.when({ inspection: true }, () => (answer.inspection === undefined ? AutomationError.of({ _tag: 'invalidReply' }, 'inspection') : Effect.map(showInspection(answer.inspection), (capture) => ({ inspection: { ...capture, ...location } })))),
        Match.when({ parameterized: true }, () => (answer.parameterized === undefined ? AutomationError.of({ _tag: 'invalidReply' }, 'parameterized') : Effect.succeed({ parameterized: { ...answer.parameterized, ...location } }))),
        Match.orElse(() => Effect.succeed({ query: { matches: answer.matches, ...location } })),
    );
});

// --- [CHANGES]

const sameElements = Schema.toEquivalence(InterfaceTree.mapFields(Struct.omit(['sequence'])));
const sameState = Option.makeEquivalence(Schema.toEquivalence(Instance.State));

const isShown = ({ tree }: InterfaceOutline) => tree.sequence > 0 || InterfaceOutline.contentContainers(tree).length > 0;

const awaitChange = Effect.fnUntraced(function* (target: ApplicationInterface, before: Option.Option<InterfaceOutline>, bound: Duration.Duration) {
    const client = yield* AutomationClient;
    const { instance } = target.watched;
    const latest = yield* Ref.make<Result.Result<InterfaceOutline, AutomationError>>(Result.fail(AutomationError.of({ _tag: 'deadlineExpired' }, target.application.name)));
    const isChanged = (read: InterfaceOutline) => Option.match(before, { onNone: () => isShown(read), onSome: (prior) => read.sequence > prior.sequence && !sameElements(read.tree, prior.tree) });
    const attempt = (event: Option.Option<InstanceEvent>) =>
        target.read().pipe(
            Effect.tap((read) => Ref.set(latest, Result.succeed(read))),
            Effect.map((read) => (isChanged(read) ? Result.succeed({ read, event }) : Result.failVoid)),
            Effect.catchIf(AutomationError.hasReason('unanswered', 'unresponsive', 'circuitOpen'), (error) =>
                Effect.as(
                    Ref.update(
                        latest,
                        Result.mapError(() => error),
                    ),
                    Result.failVoid,
                ),
            ),
        );
    const displaced = client.connections.pipe(
        Stream.filter((connection) => connection !== target.connection),
        Stream.runHead,
        Effect.andThen(AutomationError.of({ _tag: 'ended' }, instance)),
    );
    const change = yield* Effect.gen(function* () {
        const empty = { event: Option.none<InstanceEvent>(), changed: false };
        const [wakes, pending] = yield* Effect.all([Queue.dropping<void>(1), Ref.make(empty)]);
        yield* Stream.merge(
            target.events.pipe(
                Stream.filter((event) => event.change._tag !== 'started'),
                Stream.map(Option.some),
            ),
            client.follow(instance).pipe(
                Stream.map(Option.map(Struct.get('state'))),
                Stream.changesWith(sameState),
                Stream.drop(1),
                Stream.map(() => Option.none<InstanceEvent>()),
            ),
        ).pipe(
            Stream.tap(() => target.ensureAttached),
            Stream.runForEach((wake) => Ref.update(pending, ({ event, changed }) => ({ event: Option.isSome(wake) && !Option.exists(event, (previous) => previous.sequence > wake.value.sequence) ? wake : event, changed: changed || Option.isNone(wake) })).pipe(Effect.andThen(Queue.offer(wakes, undefined)))),
            Effect.forkScoped({ startImmediately: true }),
        );
        const changes = Stream.fromQueue(wakes).pipe(
            Stream.mapEffect(() => Effect.all([Ref.getAndSet(pending, empty), Ref.get(latest)])),
            Stream.filterMap(([{ event, changed }, last]) => {
                const newer = Option.filter(event, ({ sequence }) => Result.isFailure(last) || sequence > last.success.sequence);
                return changed || Option.isSome(newer) ? Result.succeed(newer) : Result.failVoid;
            }),
        );
        return yield* Stream.concat(Stream.succeed(Option.none()), changes).pipe(Stream.filterMapEffect(attempt), Stream.runHead);
    }).pipe(Effect.scoped, Effect.raceFirst(displaced), Effect.timeoutOption(bound));
    yield* target.ensureAttached;
    return yield* Option.match(Option.flatten(change), {
        onSome: Effect.succeed,
        onNone: () =>
            Ref.get(latest).pipe(
                Effect.flatMap(Effect.fromResult),
                Effect.map((read) => ({ read, event: Option.none<InstanceEvent>() })),
            ),
    });
});

// --- [SCOPES]

const isClosedOpener = (read: InterfaceOutline, node: Node) => node.live && node.element._tag === 'control' && node.element.opens !== undefined && !read.isOpen(node.element.opens);

const readSubject = Effect.fnUntraced(function* (target: ApplicationInterface, { in: given, from = 0, wait }: TreeParameters) {
    const container = Predicate.isNumber(given) ? yield* target.element(given) : given;
    const before = yield* target.current();
    const { rows } = yield* AutomationTools.Limits;
    const page = { from, count: rows };
    const address = Option.fromUndefinedOr(container);
    const scan = (scope: typeof InterfaceTree.Scope.Type) => Effect.map(target.read(scope), (outline) => ({ scope, outline }));
    const direct = Option.gen(function* () {
        const outline = yield* wait === undefined ? before : Option.none();
        const { node } = yield* Result.getSuccess(outline.visible(yield* address));
        const scope = yield* isClosedOpener(outline, node) ? Option.none() : InterfaceOutline.scopeOf(node, page);
        return scan(scope).pipe(
            Effect.map((reply) => (Array.isReadonlyArrayNonEmpty(reply.outline.tree.elements) ? Option.some({ read: reply.outline, event: Option.none<InstanceEvent>(), subject: Option.some(node), menu: Option.none<Node>(), scoped: Option.some(reply) }) : Option.none())),
            Effect.catchIf(AutomationError.hasReason('notOpen', 'absent'), () => Effect.succeedNone),
        );
    });
    const cached = yield* Option.getOrElse(direct, () => Effect.succeedNone);
    const whole = Effect.gen(function* () {
        const { read: outline, event } = wait === undefined ? { read: yield* target.read(), event: Option.none<InstanceEvent>() } : yield* awaitChange(target, before, wait);
        const read = Predicate.isString(container) ? yield* target.expand(outline, container) : outline;
        const subject = yield* Effect.fromResult(Result.transposeMapOption(address, (each) => read.resolve(each)));
        const menu = Option.gen(function* () {
            const node = yield* Option.filter(subject, (each) => isClosedOpener(read, each));
            const { locator } = yield* 'locator' in node.element ? read.map.menu(node.element.locator) : Option.none();
            return yield* Array.findFirst(read.locate(locator), ({ live }) => !live);
        });
        const scope = Option.isNone(menu) ? Option.flatMap(subject, (node) => InterfaceOutline.scopeOf(node, page)) : Option.none();
        const scoped = yield* Effect.transposeOption(Option.map(scope, scan));
        return { read, event, subject, menu, scoped };
    });
    return yield* Option.match(cached, { onNone: () => whole, onSome: Effect.succeed });
});

// --- [TREES]

const remember = Effect.fnUntraced(function* (target: ApplicationInterface, read: InterfaceOutline, nodes: readonly Extract<Node, { readonly live: false }>[]) {
    const refs = yield* target.intern(Array.dedupe(nodes.map(({ element: { locator } }) => locator)));
    const items = yield* Effect.forEach(
        nodes,
        Effect.fnUntraced(function* ({ above, name, path, containers: [owner], element }: (typeof nodes)[number]) {
            const ref = yield* Effect.fromOption(HashMap.get(refs, element.locator), () =>
                AutomationToolsError.of(
                    { _tag: 'NotInterned' },
                    Option.getOrElse(path, () => element.kind),
                ),
            );
            const label = Array.drop([...above, ...Option.toArray(name)], owner.trail.length);
            const containerPath = Option.getOrElse(read.locate(owner.locator)[0]?.path ?? Option.none(), () => (Array.isReadonlyArrayEmpty(owner.trail) ? owner.kind : owner.trail.join(' > ')));
            return { containerPath, item: { ref, kind: element.kind, ...(Array.isReadonlyArrayNonEmpty(label) && { label: label.join(' > ') }), ...(element.value !== undefined && { value: element.value }) } };
        }),
    );
    return Array.groupBy(items, Struct.get('containerPath'));
});

const inspectTree = Effect.fnUntraced(function* (target: ApplicationInterface, parameters: TreeParameters) {
    const { find, kind, unopened = false } = parameters;
    const isSearch = find !== undefined || kind !== undefined || unopened;
    const { read, event, subject, menu, scoped } = yield* readSubject(target, parameters);
    const visibleOutline = Option.match(scoped, { onNone: () => read, onSome: ({ outline }) => (Array.isReadonlyArrayNonEmpty(outline.tree.elements) ? outline : read) });
    const opened = Option.flatMap(scoped, ({ scope, outline }) => (scope._tag === 'menu' ? Option.flatMap(Array.head(outline.tree.elements), ({ ref }) => outline.get(ref)) : Option.none()));
    const focus = Option.getOrUndefined(Option.firstSomeOf([menu, opened, subject]));
    const pages = yield* isSearch && Option.isNone(subject) && !unopened ? target.readRemainingRows() : Effect.succeed([]);
    const merged = Option.getOrElse(yield* target.current(), () => read);
    const descendants = (node: Node) => (node.live ? visibleOutline.descendants(node.element.ref) : merged.recall(node.element.locator));
    const recalled = !isSearch && focus?.live === false ? [focus, ...descendants(focus)] : [];
    const items = isSearch ? merged.find({ query: find, kind, among: unopened ? merged.map.unopened.flatMap(({ control }) => merged.locate(control)) : UndefinedOr.map(focus, descendants) }) : recalled;
    const [live, rememberedNodes] = Array.partition(items, (node) => (node.live ? Result.succeed(node.element) : Result.fail(node)));
    const remembered = yield* remember(target, merged, rememberedNodes);
    const root = focus?.live === true ? visibleOutline.get(focus.element.ref) : Option.none();
    const { cursor, tool } = read.tree.pointer ?? {};
    const cursorTools = cursor?._tag === 'custom' ? Option.toArray(read.map.toolsWithCursor(cursor.digest)).flatMap(Record.keys) : [];
    const next = Option.flatMap(scoped, ({ scope, outline }) => (scope._tag === 'rows' ? Option.map(outline.page(scope).next, (from) => ({ in: scope.ref, from })) : Option.none()));
    return {
        ...(!isSearch && focus?.live !== false && { tree: Option.match(root, { onNone: () => visibleOutline.tree, onSome: ({ element }) => ({ ...visibleOutline.tree, elements: [element] }) }) }),
        ...((Array.isReadonlyArrayNonEmpty(live) || (isSearch && Array.isReadonlyArrayEmpty(rememberedNodes))) && { items: live.map((element) => ({ ...element, children: [] })) }),
        ...(Array.isReadonlyArrayNonEmpty(rememberedNodes) && { remembered: Record.map(remembered, Array.map(Struct.get('item'))) }),
        ...(Option.isSome(next) && { next: next.value }),
        ...(Option.isSome(event) && { event: event.value.change }),
        partialCollections: pages.filter(({ total, read: rows }) => total > Result.getOrElse(rows, () => 0)).map(({ read: rows, ...page }) => ({ ...page, read: Result.mapError(rows, AutomationError.classify) })),
        cursorTools: cursorTools.filter((name) => name !== tool),
    };
});

// --- [EXECUTION]

const inspectInterface = Effect.fnUntraced(function* (parameters: InspectParameters): Effect.fn.Return<Tool.Success<(typeof AutomationTools)['tools']['inspect']>, Error, AutomationClient | InterfaceMaps | Handle | Target | Scope.Scope> {
    const { current, hostState } = yield* Target;
    const target = yield* current;
    const result = yield* AutomationTools.isSemanticRead(parameters) ? inspectTree(target, parameters) : inspectNative(target, parameters);
    const host = yield* hostState([target.watched.instance]);
    yield* target.ensureAttached;
    const answer: Tool.Success<(typeof AutomationTools)['tools']['inspect']> = { ...result, ...host };
    const refs = [
        ...[...(answer.tree?.elements ?? []), ...(answer.items ?? [])].flatMap(references.element),
        ...Array.fromNullishOr(answer.remembered).flatMap((remembered) => Record.values(remembered).flat().map(Struct.get('ref'))),
        ...Array.fromNullishOr(answer.next?.in),
        ...Array.fromNullishOr(answer.event).flatMap(references.change),
        ...(answer.partialCollections ?? []).map(Struct.get('ref')),
    ];
    yield* ApplicationInterface.issue(target.watched.instance, refs, { target });
    return answer;
}, Effect.scoped);

const inspect = (options: Parameters<typeof diagnostics>[0]) => {
    const report = diagnostics(options);
    return (parameters: InspectParameters) => UndefinedOr.match(parameters.diagnostics, { onUndefined: () => inspectInterface(parameters), onDefined: (request) => Effect.bindTo(report(request), 'diagnostics') });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { inspect };
