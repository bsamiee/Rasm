import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { Array, Config, Context, Effect, Function, HashMap, HashSet, Match, Number, Option, Predicate, Record, Result, Schema, Struct, SubscriptionRef, Tuple, UndefinedOr } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [CONSTANTS] -----------------------------------------------------------------------

const NUMBERS = new Intl.ListFormat('en');

// --- [MODELS] --------------------------------------------------------------------------

const Side = GlobalFlag.Setting('longest-side')({ flag: Flag.Int('longest-side').pipe(Flag.withSchema(Capture.LongestSide), Flag.withFallbackConfig(Config.schema(Capture.LongestSide, ['longest', 'side'])), Flag.withDefault(1568), Flag.withDescription('Longest side in pixels of each image a view returns')) });
const isWatched = Schema.is(Instance.Watched);

// --- [SERVICES] ------------------------------------------------------------------------

const FrameStore = Context.Reference<HashMap.HashMap<number, Pick<typeof Capture.Frame.Type, 'frame' | 'width' | 'height'> & Pick<Instance, 'instance'> & { readonly windows: Array.NonEmptyReadonlyArray<number>; readonly bounds: Option.Option<ReturnType<typeof bounds>> }>>(
    '@rasm/automation-tools/handlers/view/FrameStore',
    { defaultValue: HashMap.empty },
);
const Render = Context.Reference<(row: Effect.Success<typeof Target.current>['row'], id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>>('@rasm/automation-tools/handlers/view/Render', {
    defaultValue: () => (row, id) => AutomationToolsError.of({ _tag: 'Unsupported', capability: 'renderer' }, `${row.name} object ${id}`),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const windows = Instance.State.matchOrElse({ running: Struct.get('windows') }, Array.empty);
const bounds = (state: Instance['state']) => HashSet.fromIterable(windows(state).map(({ number, frame }) => Tuple.make(number, frame)));
const front = (state: Instance['state']) => {
    const shown = windows(state).filter((window) => window.presented && window.kind !== 'menu');
    return Option.map(Option.firstSomeOf([Array.findFirst(shown, (window) => window.prompting || window.kind === 'window'), Array.head(shown)]), Struct.get('number'));
};
const point = Effect.fnUntraced(function* (target: Effect.Success<typeof Target.current>, { state, within }: Pick<Instance, 'state'> & { readonly within: number | string | undefined }) {
    const { instance } = target.live;
    const viewed = yield* Server.Handle.use((handle) => handle.get(FrameStore));
    const wanted = yield* Option.map(Option.fromUndefinedOr(within), (at) =>
        Option.match(
            Array.findFirst(windows(state), ({ number }) => number === at),
            { onSome: ({ number }) => Effect.succeed<number | undefined>(number), onNone: () => Effect.map(InterfaceIndex.reach(target, at), (node) => (node.live ? Array.lastNonEmpty(node.containers).window : undefined)) },
        ),
    ).pipe(Effect.transposeOption);
    const held = windows(state).flatMap(({ number, onScreen }) => viewed.pipe(HashMap.get(number), Option.toArray).filter((image) => onScreen && image.instance === instance && Option.getOrElse(wanted, () => number) === number));
    const current = Result.transposeMapOption(Option.liftPredicate(held, Array.isReadonlyArrayNonEmpty), (images) =>
        Result.liftPredicate(images, Predicate.isTupleOf(1), (several) => McpSchema.InvalidParams.make({ message: `in required among images of windows ${NUMBERS.format(several.map(({ windows: shown }) => `${Array.headNonEmpty(shown)}`))}` })).pipe(
            Result.map(Array.headNonEmpty),
            Result.filterOrFail(
                (image) => Option.exists(image.bounds, HashSet.isSubset(bounds(state))),
                ({ windows: shown }) => AutomationToolsError.of({ _tag: 'StaleImage', windows: shown }, instance),
            ),
        ),
    );
    return ([x, y]: readonly [x: number, y: number], inside: typeof Number.isLessThan = Number.isLessThan) =>
        Result.flatMap(current, (image) =>
            Option.match(image, {
                onNone: () => Result.succeed({ at: Tuple.make(x, y), windows: Array.empty<number>() }),
                onSome: ({ frame: [[left, top], [across, down]], width, height, windows: shown }) =>
                    Result.succeed({ at: Tuple.make(left + (x * across) / width, top + (y * down) / height), windows: [...shown] }).pipe(
                        Result.filterOrFail(
                            () => x >= 0 && y >= 0 && inside(x, width) && inside(y, height),
                            () => McpSchema.InvalidParams.make({ message: `point ${x},${y} outside image of ${width} by ${height} pixels` }),
                        ),
                    ),
            }),
        );
});
const emitFrames = Effect.fnUntraced(function* ({ instance, state, before }: Pick<Instance, 'instance' | 'state'> & { readonly before: Instance['state'] }, source: Capture['source'], taken: readonly (typeof Capture.Frame.Type)[]) {
    const [{ add }, handle] = yield* Effect.all([ToolCall, Server.Handle]);
    const initial = bounds(before);
    const final = bounds(state);
    const placement = taken.flatMap((frame, index) =>
        Array.match(source._tag === 'windows' && (frame.at === undefined || (index === taken.length - 1 && Predicate.isTupleOf(source.numbers, 1))) ? frame.windows : [], {
            onEmpty: Array.empty,
            onNonEmpty: (shown) => {
                const captured = HashSet.filter(initial, ([number]) => shown.includes(number));
                const settled = Option.liftPredicate(captured, (held) => HashSet.isSubset(held, final) && HashSet.some(held, ([number]) => number === shown[0]));
                return [Tuple.make(shown[0], { instance, windows: shown, bounds: settled, ...Struct.pick(frame, ['frame', 'width', 'height']) })];
            },
        }),
    );
    yield* handle.update(FrameStore, HashMap.setMany(placement));
    yield* Effect.forEach(taken, ({ png }) => add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })), { discard: true });
});
const isSparseContainer = (held: typeof Element.cases.container.Type) => held.opaque || (held.kind !== 'menuBar' && held.kind !== 'statusItem' && !held.children.some(Element.isAnyOf(['container'])) && Array.countBy(held.children, Element.isAnyOf(['control'])) <= 2);

// --- [COMPOSITION] ---------------------------------------------------------------------

const View = {
    run: Effect.fnUntraced(function* ({ of = 'front', id, in: within, annotations = false, text, duration, frames, into }: Tool.Parameters<typeof Tools.viewWithObject>) {
        const target = yield* Effect.cached(Target.current);
        const read = yield* target.pipe(Effect.flatMap(InterfaceIndex.read), Effect.cached);
        const labels = Option.toArray(yield* annotations && of !== 'document' && of !== 'object' ? Effect.asSome(read) : Effect.succeedNone)
            .flatMap(InterfaceIndex.list)
            .flatMap(({ element }) => (element._tag === 'control' && element.frame !== undefined ? [{ frame: element.frame, label: `${element.ref}` }] : []));
        const named = Effect.fromNullishOr(id);
        const take = Effect.fnUntraced(function* (snapshot: Instance, source: Capture['source']) {
            const [server, side] = yield* Effect.all([AutomationClient, Side]);
            const { instance } = snapshot;
            const index = yield* InterfaceIndex.lastOf(instance);
            const hasSparse = (numbers: ReadonlySet<number | undefined>) => Option.exists(index, (held) => InterfaceIndex.list(held).some(({ element }) => element._tag === 'container' && numbers.has(element.window) && isSparseContainer(element)));
            const needsText = (covers: Predicate.Predicate<ReturnType<typeof windows>[number]>, isSparse: typeof hasSparse = hasSparse) => {
                const targeted = windows(snapshot.state).filter(covers);
                return ((isWatched(snapshot) || Option.isSome(index)) && targeted.some(({ container }) => container === undefined)) || isSparse(new Set(targeted.map(Struct.get('number'))));
            };
            const mode = UndefinedOr.match(duration, {
                onDefined: (lasting): Capture['mode'] => ({ _tag: 'recording', keyFrameLimit: frames, duration: lasting, ...UndefinedOr.map(into, (movie) => ({ movie })) }),
                onUndefined: (): Capture['mode'] => ({
                    _tag: 'still',
                    annotations: labels,
                    text:
                        text ??
                        Capture.fields.source.match(source, {
                            windows: ({ numbers }) => needsText(({ number }) => numbers.includes(number)),
                            region: ({ frame: [[x2, y2], [w2, h2]] }) => needsText(({ presented, frame: [[x1, y1], [w1, h1]] }) => presented && x1 < x2 + w2 && x2 < x1 + w1 && y1 < y2 + h2 && y2 < y1 + h1),
                            element: ({ ref }) => {
                                const owner = Option.flatMap(index, (held) => InterfaceIndex.get(held, ref)).pipe(Option.map(({ containers }) => Array.lastNonEmpty(containers)));
                                const at = Option.flatMapNullishOr(owner, Struct.get('window'));
                                return needsText(({ number, presented }) => Option.match(at, { onNone: () => presented, onSome: (window) => window === number }), Function.constant(Option.exists(owner, isSparseContainer)));
                            },
                        }),
                }),
            });
            const { frames: taken, ...outcome } = yield* server.capture({ instance, source, longestSide: Option.some(side), mode });
            const { state } = Option.getOrElse(Record.get(Instance.byInstance(yield* SubscriptionRef.get(server.running)), instance), () => snapshot);
            yield* emitFrames({ instance, state, before: snapshot.state }, source, Array.getSuccesses(taken));
            return { instance, frames: taken.map(Result.map(Struct.omit(['png']))), ...outcome, ...Capture.fields.mode.match(mode, { still: () => ({}), recording: Struct.pick(['movie']) }) };
        });
        const show = Effect.fnUntraced(function* (pick: (state: Instance['state']) => readonly number[]) {
            const { row, live } = yield* target;
            const numbers = yield* Option.liftPredicate(pick(live.state), Array.isReadonlyArrayNonEmpty).pipe(
                Effect.fromOption(() => AutomationError.of({ _tag: 'NotOpen' }, row.name, { values: Array.match(windows(live.state), { onEmpty: () => ['no window'], onNonEmpty: Array.map(({ number, minimized }) => `window ${number} ${minimized ? 'minimized' : 'not presented'}`) }) })),
            );
            return { captures: [yield* take(live, { _tag: 'windows', numbers })] };
        });
        const captured: Tool.Success<typeof Tools.viewWithObject> = yield* Match.value(of).pipe(
            Match.when('front', () => show((state) => [...Option.toArray(front(state)), ...windows(state).flatMap(({ presented, kind, number }) => (presented && kind === 'menu' ? [number] : []))])),
            Match.when(
                'all',
                Effect.fnUntraced(function* () {
                    const { held } = yield* Server.Handle.use((handle) => handle.get(Target)).pipe(
                        Effect.filterOrFail(
                            (found) => Option.isSome(found.held) || (duration === undefined && text !== true),
                            () => McpSchema.InvalidParams.make({ message: 'of:"all" without a target takes no duration or text' }),
                        ),
                    );
                    return yield* Option.match(held, {
                        onSome: () => show((state) => windows(state).flatMap(({ presented, number }) => (presented ? [number] : []))),
                        onNone: Effect.fnUntraced(function* () {
                            const [server, side, { add }] = yield* Effect.all([AutomationClient, Side, ToolCall]);
                            const { frames: taken } = yield* server.screen({ longestSide: Option.some(side) });
                            yield* Effect.forEach(Array.getSuccesses(taken), ({ png }) => add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })), { discard: true });
                            return { captures: [{ frames: taken.map(Result.map(Struct.omit(['png']))) }] };
                        }),
                    });
                }),
            ),
            Match.when(
                'document',
                Effect.fnUntraced(function* () {
                    const [held, { running }] = yield* Effect.all([named, AutomationClient]);
                    const showing = (yield* SubscriptionRef.get(running)).flatMap((each) => {
                        const listed = windows(each.state).flatMap(({ document, number }) => (document === held ? [number] : []));
                        return Array.match(listed, { onEmpty: Array.empty, onNonEmpty: (numbers) => [{ each, numbers }] });
                    });
                    const open = yield* Effect.fromOption(Option.liftPredicate(showing, Array.isReadonlyArrayNonEmpty), () => AutomationError.of({ _tag: 'NotOpen' }, held));
                    yield* Target.hold(open.map(({ each }) => Target.Hold.Using({ instance: each.instance })));
                    return { captures: yield* Effect.forEach(open, ({ each, numbers }) => take(each, { _tag: 'windows', numbers }), { concurrency: 'unbounded' }) };
                }),
            ),
            Match.when(
                'object',
                Effect.fnUntraced(function* () {
                    const [{ row }, render, server, side, held, { add }] = yield* Effect.all([target, Render, AutomationClient, Side, named, ToolCall]);
                    const { image, title } = yield* render(row, held);
                    const { png, width, height } = yield* server.scale({ image, longestSide: side });
                    yield* add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' }));
                    return { captures: [], object: { title, width, height } };
                }),
            ),
            Match.when(
                Predicate.or(Predicate.isNumber, Predicate.isString),
                Effect.fnUntraced(function* (at: number | string) {
                    const [aim, index] = yield* Effect.all([target, read]);
                    const { state } = aim.live;
                    const { cases } = Capture.fields.source;
                    const whole = (number: number) => cases.windows.make({ numbers: [number] });
                    return yield* Option.match(
                        Array.findFirst(windows(state), ({ number }) => number === at),
                        {
                            onSome: ({ number }) => Effect.map(take(aim.live, whole(number)), (capture) => ({ captures: [capture] })),
                            onNone: Effect.fnUntraced(function* () {
                                const node = yield* InterfaceIndex.reach(aim, at);
                                const path = Option.getOrElse(Option.firstSomeOf([node.token, node.path]), () => `${at}`);
                                const refuse = () => AutomationError.of({ _tag: 'NotOpen' }, path);
                                const { element, containers } = yield* Option.liftPredicate(node, (each) => each.live).pipe(Effect.fromOption(refuse));
                                const container = Array.lastNonEmpty(containers);
                                const frame = Element.matchOrElse(element, { option: Function.constUndefined }, (each) => each.frame);
                                const source = yield* (
                                    element._tag !== 'control' || frame !== undefined || container.frame === undefined
                                        ? Array.findFirst(windows(state), (each) => each.container === element.ref).pipe(
                                              Option.map(({ number }) => whole(number)),
                                              Option.orElse(() => (container.kind !== 'statusItem' && Option.isNone(InterfaceIndex.route(index, element.ref)) ? Option.some(cases.element.make({ ref: element.ref })) : Option.none())),
                                              Option.orElse(() => Option.map(Option.fromUndefinedOr(frame), (region) => cases.region.make({ frame: region }))),
                                              Option.orElse(() => Option.map(Option.firstSomeOf([Option.fromUndefinedOr(container.window), front(state)]), whole)),
                                          )
                                        : Option.none()
                                ).pipe(Effect.fromOption(refuse));
                                const captures = [yield* take(aim.live, source)];
                                const opened = yield* element._tag === 'control' && element.opens !== undefined && container.kind !== 'statusItem' ? Effect.asSome(InterfaceIndex.read(aim, { _tag: 'menu', ref: element.ref })) : Effect.succeedNone;
                                return { captures, elements: [...containers.filter(({ kind }) => kind === 'menu'), ...Option.toArray(opened).flatMap(({ tree }) => Array.take(tree.elements, 1))] };
                            }),
                        },
                    );
                }),
            ),
            Match.orElse(
                Effect.fnUntraced(function* ([x, y, wide, high]: readonly [number, number, number, number]) {
                    const aim = yield* target;
                    const place = yield* point(aim, { state: aim.live.state, within });
                    const [origin, corner] = yield* Effect.fromResult(Result.all([place([x, y]), place([x + wide, y + high], Number.isLessThanOrEqualTo)]));
                    return { captures: [yield* take(aim.live, { _tag: 'region', frame: [origin.at, [corner.at[0] - origin.at[0], corner.at[1] - origin.at[1]]] })] };
                }),
            ),
        );
        return { ...captured, ...(yield* Target.condition(Array.flatMapNullishOr(captured.captures, ({ instance }) => instance))) };
    }, Effect.scoped),
    Side,
    Render,
    emitFrames,
    front,
    point,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { View };
