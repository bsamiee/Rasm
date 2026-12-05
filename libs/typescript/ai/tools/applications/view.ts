import { Report } from '@rasm/agent-report';
import { Instance } from '@rasm/macos-automation/application/instance';
import type { Capture } from '@rasm/macos-automation/capture';
import { AutomationClient } from '@rasm/macos-automation/client';
import { Element } from '@rasm/macos-automation/element';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Array, Cause, Config, Context, DateTime, Duration, Effect, Equal, Match, Option, Predicate, Record, Result, Schema, Struct, SubscriptionRef, Tuple } from 'effect';
import { McpSchema, type Tool } from 'effect/ai';
import { Flag, GlobalFlag } from 'effect/cli';
import { InterfaceIndex } from '#/interface-index';
import { Outline } from '#/outline';
import { Target } from '#/target';
import { Tools } from '#/tools';

// --- [TYPES] ---------------------------------------------------------------------------

type ReportRow = Report['rows'][number];
type Handle = Context.Service.Identifier<typeof Server.Handle>;

// --- [MODELS] --------------------------------------------------------------------------

const Pixels = Schema.Int.check(Schema.isGreaterThan(0));
const Side = GlobalFlag.Setting('longest-side')({
    flag: Flag.Int('longest-side').pipe(Flag.withSchema(Pixels), Flag.withFallbackConfig(Config.schema(Pixels, ['longest', 'side'])), Flag.withDefault(1568), Flag.withDescription('Longest side in pixels of each image a view returns')),
});

// --- [SERVICES] ------------------------------------------------------------------------

const FrameStore = Context.Reference<Record.ReadonlyRecord<string, Pick<typeof Capture.Frame.Type, 'frame' | 'windows' | 'width' | 'height'> & Pick<Instance, 'instance'> & { readonly named: string; readonly bounds: Record.ReadonlyRecord<string, typeof Element.Frame.Type>; readonly moved: boolean }>>(
    '@rasm/application-tools/view/FrameStore',
    { defaultValue: Record.empty },
);
const Render = Context.Reference<(row: Effect.Success<typeof Target.current>['row'], id: string) => Effect.Effect<{ readonly image: Uint8Array; readonly title: string }, Error>>('@rasm/application-tools/view/Render', {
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
const refuse = (lines: readonly ReportRow[]) => new Cause.NoSuchElementError(new Report({ rows: lines }).render());
const point = (viewed: Context.Service.Shape<typeof FrameStore>, { instance, state, window }: Pick<Instance, 'instance' | 'state'> & { readonly window: Option.Option<Parameters<typeof InterfaceIndex.open>[1]> }) => {
    const wanted = Option.map(window, (node) => (node.live ? Array.lastNonEmpty(node.containers).window : undefined));
    const listed = windows(state);
    const live = bounds(listed);
    const held = listed.flatMap(({ number, onScreen }) => (onScreen && !Option.exists(wanted, (at) => at !== number) ? Array.fromNullishOr(viewed[`${number}`]).filter((image) => image.instance === instance) : []));
    const token = Option.flatMap(window, (node) => node.token);
    const refresh = (value: string) => new Cause.NoSuchElementError(new Report({ rows: [{ head: [Option.getOrElse(token, () => 'pixels')], value }], next: Report.toolCall(Tools.view, Option.match(token, { onNone: () => ({}), onSome: (of) => ({ of }) })) }).render());
    const placed: Result.Result<Context.Service.Shape<typeof FrameStore>[string], Error> = Array.match(held, {
        onEmpty: () => Result.fail(refresh('no image of shown window')),
        onNonEmpty: (several) => (Predicate.isTupleOf(several, 1) ? Result.succeed(several[0]) : Result.fail(new Cause.IllegalArgumentError(Report.of({ in: 'required', images: several.map(Struct.get('named')) }).render()))),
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
const formatFrames = (
    { instance, state, before = state, viewed = Record.empty() }: Pick<Instance, 'instance' | 'state'> & { readonly before?: Instance['state']; readonly viewed?: Context.Service.Shape<typeof FrameStore> },
    source: Capture['source'],
    taken: readonly (typeof Capture.Frame.Type)[],
    crop: readonly string[] = [],
): readonly {
    readonly line: ReportRow;
    readonly frame: typeof Capture.Frame.Type;
    readonly placement: readonly (readonly [string, Context.Service.Shape<typeof FrameStore>[string]])[];
}[] => {
    const named = captions(state);
    const initial = bounds(windows(before));
    const final = bounds(windows(state));
    const first = Array.head(taken);
    const began = Option.flatMapNullishOr(first, (held) => held.at);
    const stored = Record.values(viewed).filter((entry) => entry.instance === instance && !entry.moved && !Record.some(entry.bounds, (rect, id) => !Equal.equals(rect, final[id])));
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
        const matching = stored.filter((entry) => (Array.isReadonlyArrayNonEmpty(frame.windows) ? entry.windows.some((number) => frame.windows.includes(number)) : intersects(entry.frame, frame.frame)));
        const fallbackSpace = Predicate.isTupleOf(matching, 1) ? Option.some(matching[0]) : Option.none();
        const space: Option.Option<Pick<typeof Capture.Frame.Type, 'frame' | 'width' | 'height'>> = source._tag === 'windows' ? Option.some(frame) : fallbackSpace;
        const center = ([[left, top], [wide, high]]: typeof Element.Frame.Type) =>
            Option.flatMap(space, ({ frame: [[x, y], [across, down]], width, height }) => {
                if (across <= 0 || down <= 0 || width <= 0 || height <= 0) {
                    return Option.none();
                }
                const cx = Math.min(width - 1, Math.max(0, Math.round(((left + wide / 2 - x) * width) / across)));
                const cy = Math.min(height - 1, Math.max(0, Math.round(((top + high / 2 - y) * height) / down)));
                return Option.some(`[${cx},${cy}]`);
            });
        const formatTableRow = (cells: readonly { readonly text: string; readonly frame: typeof Element.Frame.Type }[], rowIndex: number): ReportRow => ({
            head: [`row ${rowIndex + 1}`],
            value: cells.map(({ text: cellText, frame: cellBox }) => [...Option.toArray(center(cellBox)), Report.quoted(cellText)].join(' ')).join(' | '),
        });
        const recognized: readonly ReportRow[] = [
            ...(frame.text ?? []).map(({ text: read, frame: box, enabled }) => ({ head: Option.toArray(center(box)), value: Report.quoted(read), facts: enabled ? [] : ['disabled'] })),
            ...(frame.barcodes ?? []).map(({ payload, symbology, frame: box }) => ({ head: Option.toArray(center(box)), ...(payload === undefined ? {} : { value: Report.quoted(payload) }), facts: [symbology] })),
            ...(frame.tables ?? []).map((table) => ({ head: [...Option.toArray(center(table.frame)), 'table'], rows: table.rows.map(formatTableRow) })),
        ];
        const captured = Record.getSomes(Record.fromIterableWith(whole ? frame.windows : [], (number) => [`${number}`, Record.get(initial, `${number}`)]));
        const moved = Record.some(captured, (rectangle, id) => !Equal.equals(rectangle, final[id]));
        const placement = whole ? Array.take(frame.windows, 1).map((number) => Tuple.make(`${number}`, { instance, named: caption, bounds: captured, moved: moved || !Record.has(captured, `${number}`), ...Struct.pick(frame, ['frame', 'windows', 'width', 'height']) })) : [];
        return { line: { head, facts, ...(Array.isReadonlyArrayEmpty(recognized) ? {} : { rows: recognized }) }, frame, placement };
    });
};
const emitFrames: (
    drawn: readonly {
        readonly line: ReportRow;
        readonly frame?: Pick<typeof Capture.Frame.Type, 'png' | 'activation'>;
        readonly placement?: readonly (readonly [window: string, Context.Service.Shape<typeof FrameStore>[string]])[];
    }[],
) => Effect.Effect<readonly ReportRow[], never, Handle> = Effect.fnUntraced(function* (drawn) {
    const [{ add }, handle] = yield* Effect.all([ToolCall, Server.Handle]);
    yield* handle.update(FrameStore, (held) => ({ ...held, ...Record.fromEntries(drawn.flatMap(({ placement = [] }) => placement)) }));
    const images = drawn.flatMap(({ frame }) => Array.fromNullishOr(frame));
    yield* Effect.forEach(images, ({ png }) => add(McpSchema.ImageContent.make({ data: png, mimeType: 'image/png' })), { discard: true });
    return drawn.map(({ line }) => line);
});
const intersects = ([[x1, y1], [w1, h1]]: typeof Element.Frame.Type, [[x2, y2], [w2, h2]]: typeof Element.Frame.Type) => x1 < x2 + w2 && x2 < x1 + w1 && y1 < y2 + h2 && y2 < y1 + h1;
const isSparseContainer = (held: typeof Element.cases.container.Type) => held.opaque || (held.kind !== 'menuBar' && held.kind !== 'statusItem' && !held.children.some(Element.isAnyOf(['container'])) && held.children.filter(Element.isAnyOf(['control'])).length <= 2);
const isOpaque = (state: Instance['state'], source: Capture['source'], index: Option.Option<InterfaceIndex>, watched: boolean) => {
    const listed = windows(state);
    const described = watched || Option.isSome(index);
    if (source._tag === 'element') {
        const owner = Option.map(
            Option.flatMap(index, (held) => InterfaceIndex.get(held, source.ref)),
            ({ containers }) => Array.lastNonEmpty(containers),
        );
        const undescribed =
            described &&
            Option.match(
                Option.flatMapNullishOr(owner, ({ window }) => window),
                {
                    onNone: () => listed.some(({ presented, container }) => presented && container === undefined),
                    onSome: (at) => listed.some(({ number, container }) => number === at && container === undefined),
                },
            );
        return undescribed || Option.exists(owner, isSparseContainer);
    }
    const targeted = source._tag === 'windows' ? listed.filter(({ number }) => source.numbers.includes(number)) : listed.filter(({ presented, frame }) => presented && intersects(frame, source.frame));
    const numbers = new Set(targeted.map(Struct.get('number')));
    const undescribed = described && targeted.some(({ container }) => container === undefined);
    const sparse = Option.exists(index, (held) => InterfaceIndex.list(held).some(({ element: node }) => node._tag === 'container' && node.window !== undefined && numbers.has(node.window) && isSparseContainer(node)));
    return undescribed || sparse;
};
const capture = Effect.fnUntraced(function* (snapshot: Instance, source: Capture['source'], mode: (snapshot: Instance, source: Capture['source']) => Effect.Effect<Capture['mode'], never, Handle>, crop: readonly string[] = []) {
    const [server, side, viewed] = yield* Effect.all([AutomationClient, Side, Server.Handle.use((handle) => handle.get(FrameStore))]);
    const { instance, name = snapshot.identifier } = snapshot;
    const asked = yield* mode(snapshot, source);
    const { frames: read, restored } = yield* server.capture({ instance, source, longestSide: Option.some(side), mode: asked });
    const state = Option.match(Record.get(Instance.byInstance(yield* SubscriptionRef.get(server.running)), instance), { onNone: () => snapshot.state, onSome: Struct.get('state') });
    const numbers: readonly number[] = asked._tag === 'still' && source._tag === 'windows' ? source.numbers : [];
    const named = captions(state);
    const [taken, unread] = Array.partition(read, (each, at) => Result.mapError(each, (failure) => ({ failure, number: Option.fromUndefinedOr(numbers[at]) })));
    const subjects = source._tag === 'windows' ? unread.flatMap(({ number }) => Option.toArray(Option.map(number, (held) => (named[`${held}`] ?? [`${held}`]).join(' ')))) : crop;
    const reasons = Array.dedupe(unread.map(({ failure }) => failure.message));
    const lines: Parameters<typeof emitFrames>[0] = [
        ...formatFrames({ instance, state, before: snapshot.state, viewed }, source, taken, crop),
        ...(Array.isReadonlyArrayEmpty(unread) ? [] : [{ line: { head: Array.isReadonlyArrayEmpty(subjects) ? [] : [Report.format.list(subjects)], value: 'no image', facts: reasons, call: Target.open(name, { activate: true }) } }]),
        ...Array.fromNullishOr(restored).map(({ message }) => ({ line: { head: ['cleanup'], value: 'failed', facts: [message] } })),
    ];
    const movie: Parameters<typeof emitFrames>[0] = asked._tag === 'recording' ? Array.fromNullishOr(asked.movie).map((url) => ({ line: { head: ['movie'], value: Target.path(url) } })) : [];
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
        return Effect.fromOption(source, () => refuse([{ head: [named], value: 'not in view', call: Report.toolCall(Tools.act, { steps: [unseen ? { pointer: named, button: 'none' } : { at: named }] }) }])).pipe(Effect.flatMap((taken) => capture(target.live, taken, mode, [`crop ${named}`])));
    });
    const openers = shown.filter(({ held, within }) => held._tag === 'control' && held.opens !== undefined && within.kind !== 'statusItem');
    const opened = yield* Effect.forEach(openers, ({ held }) => InterfaceIndex.read(target, { _tag: 'menu', ref: held.ref }));
    const levels: ReturnType<typeof InterfaceIndex.locate> = node.live ? node.containers.flatMap(({ kind, ref }) => (kind === 'menu' ? Option.toArray(InterfaceIndex.get(read, ref)) : [])) : node.containers.flatMap(({ locator }) => Array.take(InterfaceIndex.locate(read, locator), 1));
    const outline = yield* Effect.forEach([...levels.map((each) => Outline.render(read, { in: Option.some(each) })), ...opened.map((menu) => Outline.render(menu, { in: Option.flatMap(Array.head(menu.tree.elements), ({ ref }) => InterfaceIndex.get(menu, ref)) }))], Effect.fromResult);
    const closed: Parameters<typeof emitFrames>[0] = node.live ? [] : [{ line: { head: [named], value: 'not open' } }];
    return [...closed, ...drawn.flat(), ...outline.flat().map((line): Parameters<typeof emitFrames>[0][number] => ({ line }))];
});
const document = Effect.fnUntraced(function* (id: string, mode: Parameters<typeof capture>[2]) {
    const { running } = yield* AutomationClient;
    const showing = Array.filterMap(yield* SubscriptionRef.get(running), (each) => {
        const numbers = windows(each.state).flatMap((shown) => (shown.document === id ? [shown.number] : []));
        return Array.isReadonlyArrayNonEmpty(numbers) ? Result.succeed({ each, numbers }) : Result.failVoid;
    });
    if (Array.isReadonlyArrayEmpty(showing)) {
        return yield* new Cause.NoSuchElementError(`document ${id}: shown in no window`);
    }
    yield* Target.hold(showing.map(({ each }) => Target.Hold.Using({ instance: each.instance })));
    const drawn = yield* Effect.forEach(showing, ({ each, numbers }) => Effect.map(capture(each, { _tag: 'windows', numbers }, mode), Array.prepend<Parameters<typeof emitFrames>[0][number]>({ line: { head: [each.name ?? each.identifier] } })), { concurrency: 'unbounded' });
    return drawn.flat();
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const View = {
    run: Effect.fnUntraced(function* ({ of = 'front', id, in: within, annotations = false, text, seconds, frames: limit, into }: Tool.Parameters<typeof Tools.viewWithObject>) {
        const target = yield* Effect.cached(Target.current);
        const read = yield* Effect.cached(Effect.flatMap(target, (aim) => InterfaceIndex.read(aim)));
        const annotated = yield* Effect.when(read, Effect.succeed(annotations && of !== 'document' && of !== 'object'));
        const labels = Option.toArray(annotated)
            .flatMap(InterfaceIndex.list)
            .flatMap(({ element: held, token }) => (held._tag === 'control' ? Option.toArray(Option.all({ frame: Option.fromUndefinedOr(held.frame), label: token })) : []));
        const named = Effect.fromNullishOr(id);
        const mode = (snapshot: Instance, source: Capture['source']): Effect.Effect<Capture['mode'], never, Handle> =>
            seconds === undefined
                ? Effect.map(text === undefined ? InterfaceIndex.lastOf(snapshot.instance) : Effect.succeedNone, (cached): Capture['mode'] => ({
                      _tag: 'still',
                      annotations: Option.exists(annotated, (held) => held.instance === snapshot.instance) ? labels : [],
                      text: text ?? isOpaque(snapshot.state, source, cached, Schema.is(Instance.Watched)(snapshot)),
                  }))
                : Effect.succeed({ _tag: 'recording', keyFrameLimit: limit, duration: Duration.seconds(seconds), ...(into === undefined ? {} : { movie: into }) });
        const drawn: Parameters<typeof emitFrames>[0] = yield* Match.value(of).pipe(
            Match.when(
                Match.is('front', 'all'),
                Effect.fnUntraced(function* (scope: 'front' | 'all') {
                    const { row, live } = yield* target;
                    const numbers = scope === 'front' ? Option.toArray(front(live.state)) : windows(live.state).flatMap(({ number, kind, presented }) => (presented && kind !== 'menu' ? [number] : []));
                    if (Array.isReadonlyArrayNonEmpty(numbers)) {
                        return yield* capture(live, { _tag: 'windows', numbers }, mode);
                    }
                    const item = Array.findFirst(InterfaceIndex.list(yield* read), ({ element: held, containers, token }) => (held._tag === 'control' && Array.lastNonEmpty(containers).kind === 'statusItem' ? token : Option.none()));
                    return yield* refuse([{ head: ['windows'], value: 'none shown', call: Option.match(item, { onNone: () => Target.open(row.name), onSome: (at) => Report.toolCall(Tools.act, { steps: [{ at }] }) }) }]);
                }),
            ),
            Match.when('document', () => Effect.flatMap(named, (held) => document(held, mode))),
            Match.when(
                'object',
                Effect.fnUntraced(function* () {
                    const [{ row }, render, server, side, held] = yield* Effect.all([target, Render, AutomationClient, Side, named]);
                    const { image, title } = yield* render(row, held);
                    const { png, width, height } = yield* server.scale({ image, longestSide: side });
                    return [{ line: { head: ['object', Report.quoted(title)], facts: [InterfaceIndex.formatValue('region')({ _tag: 'size', value: Tuple.make(width, height) })] }, frame: { png } }];
                }),
            ),
            Match.when(Predicate.isString, (at) => Effect.flatMap(Effect.all([target, read]), ([aim, held]) => element(aim, held, at, mode))),
            Match.orElse(
                Effect.fnUntraced(function* ([x, y, wide, high]: readonly [number, number, number, number]) {
                    const aim = yield* target;
                    const [viewed, window] = yield* Effect.all([Server.Handle.use((handle) => handle.get(FrameStore)), Effect.transposeOption(Option.map(Option.fromUndefinedOr(within), (at) => InterfaceIndex.reach(aim, at)))]);
                    const place = point(viewed, { ...aim.live, window });
                    const [origin, corner] = yield* Effect.fromResult(Result.all([place([x, y]), place([x + wide, y + high], 'corner')]));
                    return yield* capture(aim.live, { _tag: 'region', frame: [origin.at, [corner.at[0] - origin.at[0], corner.at[1] - origin.at[1]]] }, mode, [`crop [${[x, y, wide, high].join(',')}]`]);
                }),
            ),
        );
        const lines = yield* emitFrames(drawn);
        const fronted = drawn.flatMap(({ frame }) => Array.fromNullishOr(frame?.activation)).some((held) => held._tag === 'foreground' || (held._tag === 'restored' && !held.back));
        const subject = of === 'document' ? [] : yield* Effect.flatMap(target, ({ row, live }) => Outline.subject(row.name, live, { facts: fronted ? [Outline.say.front] : [] }));
        return new Report({ rows: [...subject, ...lines] });
    }, Effect.scoped),
    Side,
    FrameStore,
    Render,
    emitFrames,
    front,
    formatFrames,
    point,
    windows,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { View };
