import { Call, Report, Row } from '@rasm/agent-report';
import { Format } from '@rasm/format';
import type { ApplicationEntry } from '@rasm/macos-automation/application/catalog';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { Count, setting } from '@rasm/mcp/cli';
import { Handle } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/toolkit';
import { Array, Cause, Context, DateTime, Duration, Effect, Equal, Match, Option, Predicate, Record, Result, Struct, SubscriptionRef, Tuple } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { Flag } from 'effect/cli';
import { InterfaceIndex } from '#/interface-index';
import { Outline } from '#/outline';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [MODELS] --------------------------------------------------------------------------

const Side = setting('longest-side', Count, Flag.withDefault(1568), 'Longest side in pixels of each image a view returns');

// --- [SERVICES] ------------------------------------------------------------------------

const CapturedFrames = Context.Reference<Record.ReadonlyRecord<string, Pick<typeof Capture.Frame.Type, 'frame' | 'windows' | 'width' | 'height'> & Pick<Instance, 'instance'> & { readonly named: string; readonly bounds: Record.ReadonlyRecord<string, typeof Element.Frame.Type>; readonly moved: boolean }>>(
    '@rasm/application-tools/view/CapturedFrames',
    { defaultValue: Record.empty },
);
const Render = Context.Reference<(row: ApplicationEntry, id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>>('@rasm/application-tools/view/Render', {
    defaultValue: () => (row, id) => new Cause.NoSuchElementError(`object ${id}: no renderer in ${row.name}`),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const windows = (state: Instance['state']): (typeof Instance.State.cases.running.Type)['windows'] => Instance.State.matchOrElse(state, { running: Struct.get('windows') }, Array.empty);
const bounds = (listed: ReturnType<typeof windows>): Record.ReadonlyRecord<string, typeof Element.Frame.Type> => Record.fromIterableWith(listed, ({ number, frame }) => [`${number}`, frame]);
const captions = (state: Instance['state']) =>
    Record.fromIterableWith(windows(state), ({ number, container, kind = 'window', title, frame: [origin] }) => [
        `${number}`,
        container === undefined && title === undefined ? ['untitled', ...Outline.caption(kind), 'at', InterfaceIndex.formatValue('region')({ _tag: 'point', value: origin })] : Outline.caption(kind, container, title),
    ]);
const front = (state: Instance['state']) => {
    const shown = windows(state).filter((window) => window.presented && window.kind !== 'menu');
    return Option.map(Option.firstSomeOf([Array.findFirst(shown, (window) => window.prompting || window.kind === 'window'), Array.head(shown)]), Struct.get('number'));
};
const refuse = (lines: readonly Row[]) => new Cause.NoSuchElementError(Report.text(new Report({ rows: lines })));
const point = (viewed: Context.Service.Shape<typeof CapturedFrames>, { instance, state, window }: Pick<Instance, 'instance' | 'state'> & { readonly window: Option.Option<Parameters<typeof InterfaceIndex.open>[1]> }) => {
    const wanted = Option.map(window, (node) => (node.live ? Array.lastNonEmpty(node.containers).window : undefined));
    const listed = windows(state);
    const live = bounds(listed);
    const held = listed.flatMap(({ number, onScreen }) => (onScreen && !Option.exists(wanted, (at) => at !== number) ? Array.fromNullishOr(viewed[`${number}`]).filter((image) => image.instance === instance) : []));
    const token = Option.flatMap(window, (node) => node.token);
    const refresh = (value: string) => new Cause.NoSuchElementError(Report.text(new Report({ rows: [new Row({ head: [Option.getOrElse(token, () => 'pixels')], value })], next: Call.of(Tools.view, Option.match(token, { onNone: () => ({}), onSome: (of) => ({ of }) })) })));
    const placed: Result.Result<Context.Service.Shape<typeof CapturedFrames>[string], Error> = Array.match(held, {
        onEmpty: () => Result.fail(refresh('no image of shown window')),
        onNonEmpty: (several) => (Predicate.isTupleOf(several, 1) ? Result.succeed(several[0]) : Result.fail(new Cause.IllegalArgumentError(Report.text(Report.of({ in: 'required', images: several.map(Struct.get('named')) }))))),
    });
    const current = Result.filterOrFail(
        placed,
        ({ bounds: captured, moved }) => !moved && !Record.some(captured, (frame, number) => !Equal.equals(frame, live[number])),
        () => refresh('window moved since image'),
    );
    return ([x, y]: readonly [x: number, y: number], to: 'pixel' | 'corner' = 'pixel') =>
        Result.flatMap(current, ({ named, frame: [[left, top], [across, down]], width, height, windows: shown }) => {
            const within = x >= 0 && y >= 0 && width > 0 && height > 0 && (to === 'corner' ? x <= width && y <= height : x < width && y < height);
            return within ? Result.succeed({ at: Tuple.make(left + (x * across) / width, top + (y * down) / height), windows: shown }) : Result.fail(new Cause.IllegalArgumentError(`point ${x},${y}: outside ${named}, ${InterfaceIndex.formatValue('region')({ _tag: 'size', value: Tuple.make(width, height) })}`));
        });
};
const frames = ({ instance, state, before = state }: Pick<Instance, 'instance' | 'state'> & { readonly before?: Instance['state'] }, source: Capture['source'], taken: readonly (typeof Capture.Frame.Type)[], crop: readonly string[] = []) => {
    const named = captions(state);
    const initial = bounds(windows(before));
    const final = bounds(windows(state));
    const first = Array.head(taken);
    const began = Option.flatMapNullishOr(first, (held) => held.at);
    return taken.map((frame, index) => {
        const [head = ['display'], ...beside] = frame.windows.map((number) => named[`${number}`] ?? [`${number}`, ...Outline.caption('window')]);
        const [caption = 'display'] = head;
        const whole = source._tag === 'windows' && (frame.at === undefined || (index === taken.length - 1 && Predicate.isTupleOf(source.numbers, 1)));
        const follows = Array.dedupe((taken[index - 1]?.markers ?? []).map((marker) => (marker._tag === 'step' ? `step ${marker.index + 1}` : marker.change._tag)));
        const elapsed = Option.zipWith(began, Option.fromUndefinedOr(frame.at), (from, at) => DateTime.distance(from, at));
        const changed = Option.zipWith(first, Option.fromUndefinedOr(frame.changed), ({ frame: [[x, y], [across, down]], width, height }, [[left, top], [wide, high]]) => [((left - x) * width) / across, ((top - y) * height) / down, (wide * width) / across, (high * height) / down].map(Math.round).join(','));
        const facts = [
            ...beside.map(Array.join(' ')),
            InterfaceIndex.formatValue('region')({ _tag: 'size', value: Tuple.make(frame.width, frame.height) }),
            ...Option.toArray(elapsed).map((span) => (index === 0 ? 'start' : Report.format.duration(span))),
            ...(Array.isReadonlyArrayEmpty(follows) ? [] : [`after ${Report.format.list(follows)}`]),
            ...Option.toArray(changed).map((rectangle) => `changed [${rectangle}]`),
            ...(source._tag === 'windows' ? [] : crop),
            ...(frame.backingStore ? ['backing store'] : []),
            ...Array.fromNullishOr(frame.document).map((url) => `document: ${url}`),
        ];
        const captured = Record.getSomes(Record.fromIterableWith(whole ? frame.windows : [], (number) => [`${number}`, Record.get(initial, `${number}`)]));
        const moved = Record.some(captured, (rectangle, id) => !Equal.equals(rectangle, final[id]));
        const placement = whole ? Array.take(frame.windows, 1).map((number) => Tuple.make(`${number}`, { instance, named: caption, bounds: captured, moved: moved || !Record.has(captured, `${number}`), ...Struct.pick(frame, ['frame', 'windows', 'width', 'height']) })) : [];
        return { line: new Row({ head, facts }), frame, placement };
    });
};
const present = Effect.fnUntraced(function* (
    drawn: readonly {
        readonly line: Row;
        readonly frame?: Pick<typeof Capture.Frame.Type, 'png' | 'activation'>;
        readonly placement?: readonly (readonly [window: string, Context.Service.Shape<typeof CapturedFrames>[string]])[];
    }[],
) {
    const [{ add }, handle] = yield* Effect.all([ToolCall, Handle]);
    yield* handle.update(CapturedFrames, (held) => ({ ...held, ...Record.fromEntries(drawn.flatMap(({ placement = [] }) => placement)) }));
    const images = drawn.flatMap(({ frame }) => Array.fromNullishOr(frame));
    yield* Effect.forEach(images, ({ png }) => add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })), { discard: true });
    return drawn.map(({ line }) => line);
});
const capture = Effect.fnUntraced(function* (snapshot: Pick<Instance, 'instance' | 'state' | 'name' | 'identifier'>, source: Capture['source'], mode: (instance: Instance['instance']) => Capture['mode'], crop: readonly string[] = []) {
    const [server, side] = yield* Effect.all([AutomationClient, Side]);
    const { instance, name = snapshot.identifier } = snapshot;
    const asked = mode(instance);
    const read = yield* server.capture({ instance, source, longestSide: Option.some(side), mode: asked });
    const state = Option.match(Record.get(Instance.byInstance(yield* SubscriptionRef.get(server.running)), instance), { onNone: () => snapshot.state, onSome: Struct.get('state') });
    const numbers: readonly number[] = asked._tag === 'still' && source._tag === 'windows' ? source.numbers : [];
    const named = captions(state);
    const [taken, unread] = Array.partition(read, (each, at) => Result.mapError(each, (failure) => ({ failure, number: Option.fromUndefinedOr(numbers[at]) })));
    const subjects = source._tag === 'windows' ? unread.flatMap(({ number }) => Option.toArray(Option.map(number, (held) => (named[`${held}`] ?? [`${held}`]).join(' ')))) : crop;
    const reasons = Array.dedupe(unread.map(({ failure }) => failure.message));
    const lines: Parameters<typeof present>[0] = [
        ...frames({ instance, state, before: snapshot.state }, source, taken, crop),
        ...(Array.isReadonlyArrayEmpty(unread) ? [] : [{ line: new Row({ head: Array.isReadonlyArrayEmpty(subjects) ? [] : [Report.format.list(subjects)], value: 'no image', facts: reasons, call: Target.open(name, { activate: true }) }) }]),
    ];
    const movie: Parameters<typeof present>[0] = asked._tag === 'recording' ? Array.fromNullishOr(asked.movie).map((url) => ({ line: new Row({ head: ['movie'], value: Format.path(url) }) })) : [];
    return Array.isReadonlyArrayEmpty(taken) ? yield* refuse(lines.map(({ line }) => line)) : [...movie, ...lines];
});
const element = Effect.fnUntraced(function* (target: Effect.Success<typeof Target.current>, read: InterfaceIndex, at: string, mode: Parameters<typeof capture>[2]) {
    const node = yield* InterfaceIndex.reach(target, at);
    const named = Option.getOrElse(node.token, () => at);
    const shown = node.live ? [{ held: node.element, within: Array.lastNonEmpty(node.containers) }] : [];
    const drawn = yield* Effect.forEach(shown, ({ held, within }) => {
        const frame = Element.match(held, { container: (each) => each.frame, control: (each) => each.frame ?? within.frame, option: () => undefined });
        const unseen = held._tag === 'control' && held.frame === undefined && within.frame !== undefined;
        const part = within.kind === 'statusItem' || Option.isSome(InterfaceIndex.route(read, held.ref)) ? Option.map(Option.fromUndefinedOr(frame), (region): Capture['source'] => ({ _tag: 'region', frame: region })) : Option.some<Capture['source']>({ _tag: 'element', ref: held.ref });
        const root = Array.findFirst(windows(target.live.state), (each) => (each.container === held.ref ? Option.some(each.number) : Option.none()));
        const whole = Option.firstSomeOf([root, ...(Option.isNone(part) ? [Option.fromUndefinedOr(within.window), front(target.live.state)] : [])]);
        const source: Option.Option<Capture['source']> = unseen ? Option.none() : Option.firstSomeOf([Option.map(whole, (number): Capture['source'] => ({ _tag: 'windows', numbers: [number] })), part]);
        return Effect.fromOption(source, () => refuse([new Row({ head: [named], value: 'not in view', call: Call.of(Tools.act, { steps: [unseen ? { pointer: named, button: 'none' } : { at: named }] }) })])).pipe(Effect.flatMap((taken) => capture(target.live, taken, mode, [`crop ${named}`])));
    });
    const openers = shown.filter(({ held, within }) => held._tag === 'control' && held.opens !== undefined && within.kind !== 'statusItem');
    const opened = yield* Effect.forEach(openers, ({ held }) => InterfaceIndex.read(target, { _tag: 'menu', ref: held.ref }));
    const levels: ReturnType<typeof InterfaceIndex.locate> = node.live ? node.containers.flatMap(({ kind, ref }) => (kind === 'menu' ? Option.toArray(InterfaceIndex.get(read, ref)) : [])) : node.containers.flatMap(({ locator }) => Array.take(InterfaceIndex.locate(read, locator), 1));
    const outline = yield* Effect.forEach([...levels.map((each) => Outline.render(read, { in: Option.some(each) })), ...opened.map((menu) => Outline.render(menu, { in: Option.flatMap(Array.head(menu.tree.elements), ({ ref }) => InterfaceIndex.get(menu, ref)) }))], Effect.fromResult);
    return [...drawn.flat(), ...outline.flat().map((line): Parameters<typeof present>[0][number] => ({ line }))];
});
const document = Effect.fnUntraced(function* (id: string, mode: Parameters<typeof capture>[2]) {
    const { running } = yield* AutomationClient;
    const showing = Array.filterMap(yield* SubscriptionRef.get(running), (each) => {
        const numbers = windows(each.state).flatMap((shown) => (shown.document === id ? [shown.number] : []));
        return Array.isReadonlyArrayNonEmpty(numbers) ? Result.succeed({ each, numbers }) : Result.failVoid;
    });
    yield* Effect.when(new Cause.NoSuchElementError(`document ${id}: shown in no window`), Effect.succeed(Array.isReadonlyArrayEmpty(showing)));
    yield* Target.hold(showing.map(({ each }) => Target.Hold.Using({ instance: each.instance })));
    const drawn = yield* Effect.forEach(showing, ({ each, numbers }) => Effect.map(capture(each, { _tag: 'windows', numbers }, mode), Array.prepend<Parameters<typeof present>[0][number]>({ line: new Row({ head: [each.name ?? each.identifier] }) })), { concurrency: 'unbounded' });
    return drawn.flat();
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const View = {
    run: Effect.fnUntraced(function* ({ of = 'front', id, in: within, annotations = false, seconds, frames: limit, into }: Tool.Parameters<typeof Tools.rendering>) {
        const target = yield* Effect.cached(Target.current);
        const read = yield* Effect.cached(Effect.flatMap(target, (aim) => InterfaceIndex.read(aim)));
        const annotated = yield* Effect.when(read, Effect.succeed(annotations));
        const labels = Option.toArray(annotated)
            .flatMap(InterfaceIndex.list)
            .flatMap(({ element: held, token }) => (held._tag === 'control' ? Option.toArray(Option.all({ frame: Option.fromUndefinedOr(held.frame), label: token })) : []));
        const named = Effect.fromNullishOr(id);
        const mode = (instance: Instance['instance']): Capture['mode'] =>
            seconds === undefined ? { _tag: 'still', annotations: Option.exists(annotated, (held) => held.instance === instance) ? labels : [] } : { _tag: 'recording', keyFrameLimit: limit, duration: Duration.seconds(seconds), ...(into === undefined ? {} : { movie: into }) };
        const drawn: Parameters<typeof present>[0] = yield* Match.value(of).pipe(
            Match.when(
                Match.is('front', 'all'),
                Effect.fnUntraced(function* (scope: 'front' | 'all') {
                    const { row, live } = yield* target;
                    const numbers = scope === 'front' ? Option.toArray(front(live.state)) : windows(live.state).flatMap(({ number, kind, presented }) => (presented && kind !== 'menu' ? [number] : []));
                    if (Array.isReadonlyArrayNonEmpty(numbers)) {
                        return yield* capture(live, { _tag: 'windows', numbers }, mode);
                    }
                    const item = Array.findFirst(InterfaceIndex.list(yield* read), ({ element: held, containers, token }) => (held._tag === 'control' && Array.lastNonEmpty(containers).kind === 'statusItem' ? token : Option.none()));
                    return yield* refuse([new Row({ head: ['windows'], value: 'none shown', call: Option.match(item, { onNone: () => Target.open(row.name), onSome: (at) => Call.of(Tools.act, { steps: [{ at }] }) }) })]);
                }),
            ),
            Match.when('document', () => Effect.flatMap(named, (held) => document(held, mode))),
            Match.when(
                'object',
                Effect.fnUntraced(function* () {
                    const [{ row }, render, server, side, held] = yield* Effect.all([target, Render, AutomationClient, Side, named]);
                    const { image, title } = yield* render(row, held);
                    const { png, width, height } = yield* server.scale({ image, longestSide: side });
                    return [{ line: new Row({ head: ['object', Format.quoted(title)], facts: [InterfaceIndex.formatValue('region')({ _tag: 'size', value: Tuple.make(width, height) })] }), frame: { png } }];
                }),
            ),
            Match.when(Predicate.isString, (at) => Effect.flatMap(Effect.all([target, read]), ([aim, held]) => element(aim, held, at, mode))),
            Match.orElse(
                Effect.fnUntraced(function* ([x, y, wide, high]: readonly [number, number, number, number]) {
                    const aim = yield* target;
                    const [viewed, window] = yield* Effect.all([Handle.use((handle) => handle.get(CapturedFrames)), Effect.transposeOption(Option.map(Option.fromUndefinedOr(within), (at) => InterfaceIndex.reach(aim, at)))]);
                    const place = point(viewed, { ...aim.live, window });
                    const [origin, corner] = yield* Effect.fromResult(Result.all([place([x, y]), place([x + wide, y + high], 'corner')]));
                    return yield* capture(aim.live, { _tag: 'region', frame: [origin.at, [corner.at[0] - origin.at[0], corner.at[1] - origin.at[1]]] }, mode, [`crop [${[x, y, wide, high].join(',')}]`]);
                }),
            ),
        );
        const lines = yield* present(drawn);
        const fronted = drawn.flatMap(({ frame }) => Array.fromNullishOr(frame?.activation)).some((held) => held._tag === 'foreground' || (held._tag === 'restored' && !held.back));
        const subject = of === 'document' ? [] : yield* Effect.flatMap(target, ({ row, live }) => Outline.subject(row.name, live, { facts: fronted ? [Outline.say.front] : [] }));
        return new Report({ rows: [...subject, ...lines] });
    }, Effect.scoped),
    Side,
    CapturedFrames,
    Render,
    present,
    front,
    frames,
    point,
    windows,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { View };
