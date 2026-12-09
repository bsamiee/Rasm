import { Instance } from '@rasm/macos-automation/application/instance';
import { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Element } from '@rasm/macos-automation/interface/element';
import { ToolCall } from '@rasm/mcp/protocol/tool-call';
import { Server } from '@rasm/mcp/server';
import { SearchError } from '@rasm/search/errors';
import { Array, Config, Context, Effect, HashMap, Match, Option, Predicate, Record, Result, Schema, Struct, SubscriptionRef, Tuple } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { AutomationToolsError } from '#/errors';
import { InterfaceIndex } from '#/handle/interface-index';
import { Target } from '#/target';
import type { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type Handle = Context.Service.Identifier<typeof Server.Handle>;
type Shown = Tool.Success<typeof Tools.viewWithObject>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const NUMBERS = new Intl.ListFormat('en');

// --- [MODELS] --------------------------------------------------------------------------

const Side = GlobalFlag.Setting('longest-side')({
    flag: Flag.Int('longest-side').pipe(Flag.withSchema(Capture.LongestSide), Flag.withFallbackConfig(Config.schema(Capture.LongestSide, ['longest', 'side'])), Flag.withDefault(1568), Flag.withDescription('Longest side in pixels of each image a view returns')),
});

// --- [SERVICES] ------------------------------------------------------------------------

const FrameStore = Context.Reference<HashMap.HashMap<number, Pick<typeof Capture.Frame.Type, 'frame' | 'windows' | 'width' | 'height'> & Pick<Instance, 'instance'> & { readonly bounds: HashMap.HashMap<number, typeof Element.Frame.Type>; readonly moved: boolean }>>('@rasm/automation-tools/handlers/view/FrameStore', {
    defaultValue: HashMap.empty,
});
const Render = Context.Reference<(row: Effect.Success<typeof Target.current>['row'], id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>>('@rasm/automation-tools/handlers/view/Render', {
    defaultValue: () => (row, id) => AutomationToolsError.of({ _tag: 'Unsupported', capability: 'renderer' }, `${row.name} object ${id}`),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const windows = (state: Instance['state']): (typeof Instance.State.cases.running.Type)['windows'] => Instance.State.matchOrElse(state, { running: Struct.get('windows') }, Array.empty);
const bounds = (listed: ReturnType<typeof windows>) => HashMap.fromIterable(listed.map(({ number, frame }) => [number, frame] as const));
const front = (state: Instance['state']) => {
    const shown = windows(state).filter((window) => window.presented && window.kind !== 'menu');
    return Option.map(Option.firstSomeOf([Array.findFirst(shown, (window) => window.prompting || window.kind === 'window'), Array.head(shown)]), Struct.get('number'));
};
const point = (viewed: Context.Service.Shape<typeof FrameStore>, { instance, state, window }: Pick<Instance, 'instance' | 'state'> & { readonly window: Option.Option<Parameters<typeof InterfaceIndex.open>[1]> }) => {
    const wanted = Option.map(window, (node) => (node.live ? Array.lastNonEmpty(node.containers).window : undefined));
    const listed = windows(state);
    const live = bounds(listed);
    const held = listed.flatMap(({ number, onScreen }) => (onScreen && !Option.exists(wanted, (at) => at !== number) ? viewed.pipe(HashMap.get(number), Option.toArray).filter((image) => image.instance === instance) : []));
    const placed: Result.Result<HashMap.HashMap.Value<Context.Service.Shape<typeof FrameStore>>, Error> = Array.match(held, {
        onEmpty: () => Result.fail(SearchError.of({ subject: 'image of a shown window' })),
        onNonEmpty: (several) => (Predicate.isTupleOf(several, 1) ? Result.succeed(several[0]) : Result.fail(McpSchema.InvalidParams.make({ message: `in required among images of windows ${NUMBERS.format(several.flatMap(({ windows: shown }) => Array.take(shown, 1).map((number) => `${number}`)))}` }))),
    });
    const current = Result.filterOrFail(
        placed,
        ({ bounds: captured, moved }) => !moved && !HashMap.some(captured, (frame, number) => !live.pipe(HashMap.get(number), Option.contains(frame))),
        ({ windows: shown }) => AutomationToolsError.of({ _tag: 'StaleImage', windows: Array.isReadonlyArrayNonEmpty(shown) ? shown : [0] }, instance),
    );
    return ([x, y]: readonly [x: number, y: number], to: 'pixel' | 'corner' = 'pixel') =>
        Result.flatMap(current, ({ frame: [[left, top], [across, down]], width, height, windows: shown }) => {
            const within = x >= 0 && y >= 0 && width > 0 && height > 0 && (to === 'corner' ? x <= width && y <= height : x < width && y < height);
            return within ? Result.succeed({ at: Tuple.make(left + (x * across) / width, top + (y * down) / height), windows: shown }) : Result.fail(McpSchema.InvalidParams.make({ message: `point ${x},${y} outside image of ${width} by ${height} pixels` }));
        });
};
const emitFrames: (shown: { readonly instance: Instance['instance']; readonly state: Instance['state']; readonly before: Instance['state'] }, source: Capture['source'], taken: readonly (typeof Capture.Frame.Type)[]) => Effect.Effect<void, never, Handle> = Effect.fnUntraced(function* (
    { instance, state, before },
    source,
    taken,
) {
    const [{ add }, handle] = yield* Effect.all([ToolCall, Server.Handle]);
    const initial = bounds(windows(before));
    const final = bounds(windows(state));
    const placement = taken.flatMap((frame, index) => {
        const whole = source._tag === 'windows' && (frame.at === undefined || (index === taken.length - 1 && Predicate.isTupleOf(source.numbers, 1)));
        const captured = HashMap.filter(initial, (_, number) => whole && frame.windows.includes(number));
        const moved = HashMap.some(captured, (rectangle, number) => !final.pipe(HashMap.get(number), Option.contains(rectangle)));
        return whole ? Array.take(frame.windows, 1).map((number) => Tuple.make(number, { instance, bounds: captured, moved: moved || !HashMap.has(captured, number), ...Struct.pick(frame, ['frame', 'windows', 'width', 'height']) })) : [];
    });
    yield* handle.update(FrameStore, HashMap.setMany(placement));
    yield* Effect.forEach(taken, ({ png }) => add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })), { discard: true });
});
const isSparseContainer = (held: typeof Element.cases.container.Type) => held.opaque || (held.kind !== 'menuBar' && held.kind !== 'statusItem' && !held.children.some(Element.isAnyOf(['container'])) && held.children.filter(Element.isAnyOf(['control'])).length <= 2);
const capture = Effect.fnUntraced(function* (snapshot: Instance, source: Capture['source'], mode: (snapshot: Instance, source: Capture['source']) => Effect.Effect<Capture['mode'], never, Handle>) {
    const [server, side] = yield* Effect.all([AutomationClient, Side]);
    const { instance } = snapshot;
    const asked = yield* mode(snapshot, source);
    const { frames, restored } = yield* server.capture({ instance, source, longestSide: Option.some(side), mode: asked });
    const state = Option.match(Record.get(Instance.byInstance(yield* SubscriptionRef.get(server.running)), instance), { onNone: () => snapshot.state, onSome: Struct.get('state') });
    yield* emitFrames({ instance, state, before: snapshot.state }, source, Array.getSuccesses(frames));
    return {
        instance,
        frames: frames.map(Result.map(Struct.omit(['png']))),
        ...(restored === undefined ? {} : { restored }),
        ...(asked._tag === 'recording' && asked.movie !== undefined ? { movie: asked.movie } : {}),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const View = {
    run: Effect.fnUntraced(function* ({ of = 'front', id, in: within, annotations = false, text, duration, frames, into }: Tool.Parameters<typeof Tools.viewWithObject>) {
        const target = yield* Effect.cached(Target.current);
        const read = yield* target.pipe(Effect.flatMap(InterfaceIndex.read), Effect.cached);
        const annotated = yield* Effect.when(read, Effect.succeed(annotations && of !== 'document' && of !== 'object'));
        const labels = Option.toArray(annotated)
            .flatMap(InterfaceIndex.list)
            .flatMap(({ element }) => (element._tag === 'control' && element.frame !== undefined ? [{ frame: element.frame, label: `${element.ref}` }] : []));
        const named = Effect.fromNullishOr(id);
        const mode = Effect.fnUntraced(function* (snapshot: Instance, source: Capture['source']) {
            if (duration !== undefined) {
                return { _tag: 'recording', keyFrameLimit: frames, duration, ...(into === undefined ? {} : { movie: into }) } satisfies Capture['mode'];
            }
            const still = { _tag: 'still', annotations: Option.exists(annotated, (held) => held.instance === snapshot.instance) ? labels : [] } as const;
            if (text !== undefined) {
                return { ...still, text } satisfies Capture['mode'];
            }
            const index = yield* InterfaceIndex.lastOf(snapshot.instance);
            const listed = windows(snapshot.state);
            const described = Schema.is(Instance.Watched)(snapshot) || Option.isSome(index);
            if (source._tag === 'element') {
                const owner = index.pipe(
                    Option.flatMap((held) => InterfaceIndex.get(held, source.ref)),
                    Option.map(({ containers }) => Array.lastNonEmpty(containers)),
                );
                const undescribed = described && owner.pipe(Option.flatMapNullishOr(Struct.get('window')), Option.match({ onNone: () => listed.some(({ presented, container }) => presented && container === undefined), onSome: (at) => listed.some(({ number, container }) => number === at && container === undefined) }));
                return { ...still, text: undescribed || Option.exists(owner, isSparseContainer) } satisfies Capture['mode'];
            }
            const targeted = Match.value(source).pipe(
                Match.tagsExhaustive({
                    windows: ({ numbers }) => listed.filter(({ number }) => numbers.includes(number)),
                    region: ({ frame: [[x2, y2], [w2, h2]] }) => listed.filter(({ presented, frame: [[x1, y1], [w1, h1]] }) => presented && x1 < x2 + w2 && x2 < x1 + w1 && y1 < y2 + h2 && y2 < y1 + h1),
                }),
            );
            const numbers = new Set(targeted.map(Struct.get('number')));
            const sparse = Option.toArray(index)
                .flatMap(InterfaceIndex.list)
                .some(({ element }) => element._tag === 'container' && element.window !== undefined && numbers.has(element.window) && isSparseContainer(element));
            return { ...still, text: (described && targeted.some(({ container }) => container === undefined)) || sparse } satisfies Capture['mode'];
        });
        const captured: Shown = yield* Match.value(of).pipe(
            Match.when(
                Match.is('front', 'all'),
                Effect.fnUntraced(function* (scope: 'front' | 'all') {
                    const { held } = yield* Server.Handle.use((handle) => handle.get(Target));
                    if (scope === 'all' && Option.isNone(held)) {
                        const [server, side, { add }] = yield* Effect.all([AutomationClient, Side, ToolCall]);
                        yield* Effect.when(McpSchema.InvalidParams.make({ message: 'of:"all" without a target takes no duration or text' }), Effect.succeed(duration !== undefined || text === true));
                        const screen = yield* server.screen({ longestSide: Option.some(side) });
                        yield* Effect.forEach(Array.getSuccesses(screen.frames), ({ png }) => add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })), { discard: true });
                        return { captures: [{ frames: screen.frames.map(Result.map(Struct.omit(['png']))) }] } satisfies Shown;
                    }
                    const { row, live } = yield* target;
                    const presented = windows(live.state).filter(Struct.get('presented'));
                    const numbers = scope === 'front' ? [...Option.toArray(front(live.state)), ...presented.filter(({ kind }) => kind === 'menu').map(Struct.get('number'))] : presented.map(Struct.get('number'));
                    if (Array.isArrayNonEmpty(numbers)) {
                        return { captures: [yield* capture(live, { _tag: 'windows', numbers }, mode)] } satisfies Shown;
                    }
                    return yield* AutomationError.of({ _tag: 'NotOpen' }, row.name);
                }),
            ),
            Match.when(
                'document',
                Effect.fnUntraced(function* () {
                    const [held, { running }] = yield* Effect.all([named, AutomationClient]);
                    const showing = Array.filterMap(yield* SubscriptionRef.get(running), (each) => {
                        const numbers = windows(each.state).flatMap((shown) => (shown.document === held ? [shown.number] : []));
                        return Array.isReadonlyArrayNonEmpty(numbers) ? Result.succeed({ each, numbers }) : Result.failVoid;
                    });
                    yield* Effect.when(AutomationError.of({ _tag: 'NotOpen' }, held), Effect.succeed(Array.isReadonlyArrayEmpty(showing)));
                    yield* Target.hold(showing.map(({ each }) => Target.Hold.Using({ instance: each.instance })));
                    return { captures: yield* Effect.forEach(showing, ({ each, numbers }) => capture(each, { _tag: 'windows', numbers }, mode), { concurrency: 'unbounded' }) } satisfies Shown;
                }),
            ),
            Match.when(
                'object',
                Effect.fnUntraced(function* () {
                    const [{ row }, render, server, side, held, { add }] = yield* Effect.all([target, Render, AutomationClient, Side, named, ToolCall]);
                    const { image, title } = yield* render(row, held);
                    const { png, width, height } = yield* server.scale({ image, longestSide: side });
                    yield* add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' }));
                    return { captures: [], object: { title, width, height } } satisfies Shown;
                }),
            ),
            Match.when(
                Predicate.or(Predicate.isNumber, Predicate.isString),
                Effect.fnUntraced(function* (at: number | string) {
                    const [aim, index] = yield* Effect.all([target, read]);
                    const node = yield* InterfaceIndex.reach(aim, at);
                    const path = Option.getOrElse(Option.firstSomeOf([node.token, node.path]), () => `${at}`);
                    const shown = node.live ? [{ held: node.element, container: Array.lastNonEmpty(node.containers) }] : [];
                    yield* Effect.when(AutomationError.of({ _tag: 'NotOpen' }, path), Effect.succeed(!node.live));
                    const captures = yield* Effect.forEach(shown, ({ held, container }) => {
                        const frame = Element.match(held, { container: (each) => each.frame, control: (each) => each.frame ?? container.frame, option: () => undefined });
                        const unseen = held._tag === 'control' && held.frame === undefined && container.frame !== undefined;
                        const part = container.kind === 'statusItem' || Option.isSome(InterfaceIndex.route(index, held.ref)) ? Option.map(Option.fromUndefinedOr(frame), (region): Capture['source'] => ({ _tag: 'region', frame: region })) : Option.some<Capture['source']>({ _tag: 'element', ref: held.ref });
                        const root = Array.findFirst(windows(aim.live.state), (each) => (each.container === held.ref ? Option.some(each.number) : Option.none()));
                        const whole = Option.firstSomeOf([root, ...(Option.isNone(part) ? [Option.fromUndefinedOr(container.window), front(aim.live.state)] : [])]);
                        const source: Option.Option<Capture['source']> = unseen ? Option.none() : Option.firstSomeOf([Option.map(whole, (number): Capture['source'] => ({ _tag: 'windows', numbers: [number] })), part]);
                        return Effect.fromOption(source, () => AutomationError.of({ _tag: 'NotOpen' }, path)).pipe(Effect.flatMap((taken) => capture(aim.live, taken, mode)));
                    });
                    const openers = shown.filter(({ held, container }) => held._tag === 'control' && held.opens !== undefined && container.kind !== 'statusItem');
                    const opened = yield* Effect.forEach(openers, ({ held }) => InterfaceIndex.read(aim, { _tag: 'menu', ref: held.ref }));
                    const levels = shown.flatMap(() => (node.live ? node.containers.filter(({ kind }) => kind === 'menu') : []));
                    return { captures, elements: [...levels, ...opened.flatMap(({ tree }) => Array.take(tree.elements, 1))] } satisfies Shown;
                }),
            ),
            Match.orElse(
                Effect.fnUntraced(function* ([x, y, wide, high]: readonly [number, number, number, number]) {
                    const aim = yield* target;
                    const [viewed, window] = yield* Effect.all([Server.Handle.use((handle) => handle.get(FrameStore)), Option.map(Option.fromUndefinedOr(within), (at) => InterfaceIndex.reach(aim, at)).pipe(Effect.transposeOption)]);
                    const place = point(viewed, { ...aim.live, window });
                    const [origin, corner] = yield* Effect.fromResult(Result.all([place([x, y]), place([x + wide, y + high], 'corner')]));
                    return { captures: [yield* capture(aim.live, { _tag: 'region', frame: [origin.at, [corner.at[0] - origin.at[0], corner.at[1] - origin.at[1]]] }, mode)] } satisfies Shown;
                }),
            ),
        );
        return { ...captured, ...(yield* Target.condition(captured.captures.flatMap(({ instance }) => (instance === undefined ? [] : [instance])))) };
    }, Effect.scoped),
    Side,
    FrameStore,
    Render,
    emitFrames,
    front,
    point,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { View };
