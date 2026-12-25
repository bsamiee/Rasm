import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Array, Effect, MutableRef, Number, Option, Queue, Record, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { PanZoomArea } from '#/pan-zoom/area';
import { Snapping } from '#/pan-zoom/snapping';

// --- [VALUES] --------------------------------------------------------------------------

const arrowDirections: Record.ReadonlyRecord<string, Point> = { ArrowLeft: Point.of(-1, 0), ArrowRight: Point.of(1, 0), ArrowUp: Point.of(0, -1), ArrowDown: Point.of(0, 1) };

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    id: Schema.NonEmptyString,
    label: Schema.NonEmptyString,
    box: Box,
    groupIds: Schema.Array(Schema.String).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
    snapping: Schema.optionalKey(Snapping),
    threshold: Schema.optionalKey(Box.Extent),
    step: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))),
    largeStep: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(10))),
    autoPan: Schema.Struct({ margin: Box.Extent, speed: Box.Extent }).pipe(Schema.withConstructorDefault(Effect.succeed({ margin: 32, speed: 900 }))),
    disabled: Schema.optionalKey(Schema.Boolean),
});

const Model = Schema.TaggedUnion({ Idle: {}, Dragging: { grabOffset: Point, result: Snapping.Result } });

const Message = UiSchema.TaggedEnum({ Started: { pointer: Point }, Dragged: { pointer: Point, scale: Schema.Finite, autoPanVelocity: Point }, Ended: {}, Cancelled: {}, PressedArrow: { direction: Point, delta: Point } });

const Events = UiSchema.TaggedEnum({ Dragged: { ids: Schema.Array(Schema.String), delta: Point }, Moved: { ids: Schema.Array(Schema.String), delta: Point, targetId: Schema.Option(Schema.String) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const idle = Model.cases.Idle.make({});

const Handle = Mount.makeStream('MoveHandle', { args: { move: Move.Args, autoPan: Options.fields.autoPan, step: Schema.Finite, largeStep: Schema.Finite } }, (node: HTMLElement, initial, changes) => {
    const latest = MutableRef.make(initial);
    const pointer = MutableRef.make(Option.none<Point>());
    const viewport = node.closest('[data-pan-zoom-area]');
    const plane = new CoordinateSpace(node.closest<HTMLElement>('[data-pan-zoom-plane]') ?? node.ownerDocument.body);
    const toPlane = (client: Point) => {
        const { x, y } = plane.fromClient().transformPoint(client);
        return Point.of(x, y);
    };
    const autoPanVelocity = ({ x, y }: Point) => {
        const { margin, speed } = MutableRef.get(latest).autoPan;
        const { left, right, top, bottom } = viewport?.getBoundingClientRect() ?? new DOMRect();
        const depth = (distance: number) => Number.clamp((margin - distance) / margin, { minimum: 0, maximum: 1 });
        return viewport === null ? Point.zero : Point.scale(Point.of(depth(right - x) - depth(x - left), depth(bottom - y) - depth(y - top)), speed);
    };
    const readDrag = (client: Point) => {
        const { a, b } = plane.fromClient();
        return Message.Dragged({ pointer: toPlane(client), scale: 1 / Math.hypot(a, b), autoPanVelocity: autoPanVelocity(client) });
    };
    const read = (event: typeof Move.Event.Type): readonly (typeof Message.Type)[] => {
        MutableRef.set(pointer, Move.Event.isAnyOf(['Started', 'Moved'])(event) ? Option.some(Point.of(event.x, event.y)) : Option.none());
        return Move.Event.match(event, { Hovered: () => [], Exited: () => [], Started: ({ x, y }) => [Message.Started({ pointer: toPlane(Point.of(x, y)) })], Moved: ({ x, y }) => [readDrag(Point.of(x, y))], Ended: () => [Message.Ended()], Cancelled: () => [Message.Cancelled()] });
    };
    return Stream.callback<typeof Message.Type>(
        Effect.fnUntraced(function* (queue) {
            const signal = yield* Effect.abortSignal;
            const sendEach = <Value>(values: Stream.Stream<Value>, toMessages: (value: Value) => readonly (typeof Message.Type)[]) =>
                Effect.forkScoped(
                    Stream.runForEach(values, (value) => Effect.sync(() => Queue.offerAllUnsafe(queue, toMessages(value)))),
                    { startImmediately: true },
                );
            node.addEventListener(
                'keydown',
                (event) => {
                    const { step, largeStep, move } = MutableRef.get(latest);
                    Record.get(arrowDirections, event.key).pipe(
                        Option.filter(() => move.disabled !== true && !event.ctrlKey && !event.metaKey && !event.altKey),
                        Option.map((direction) => {
                            event.preventDefault();
                            const delta = Point.subtract(toPlane(Point.scale(direction, event.shiftKey ? largeStep : step)), toPlane(Point.zero));
                            return Queue.offerUnsafe(queue, Message.PressedArrow({ direction, delta }));
                        }),
                    );
                },
                { signal },
            );
            yield* sendEach(
                changes.pipe(
                    Stream.tap((next) => Effect.sync(() => MutableRef.set(latest, next))),
                    Stream.map(Struct.get('move')),
                    Stream.changesWith(Schema.toEquivalence(Move.Args)),
                    (moves) => Move.stream(node, initial.move, moves),
                ),
                read,
            );
            yield* sendEach(plane.changes, () => pointer.pipe(MutableRef.get, Option.map(readDrag), Option.toArray));
        }),
    );
});

const MoveHandle = Object.assign(
    Html.component({ name: 'MoveHandle', props: Options, model: Model, message: Message, events: Events }).make({
        init: () => idle,
        onPropsChange: ({ disabled }) => (disabled === true ? Message.Cancelled() : undefined),
        update: ($, message) => {
            const { id, box, groupIds, snapping } = $.props;
            const { model } = $;
            const ids = [id, ...groupIds];
            const origin = Point.of(box.x, box.y);
            const released = $.set(idle)
                .emit(Events.Dragged({ ids, delta: Point.zero }))
                .send(PanZoomArea.Key, PanZoomArea.Message.AutoPanned({ velocity: Point.zero }))
                .send(PanZoomArea.Key, PanZoomArea.Message.Pinned({ ids: [] }));
            const isDragging = Model.guards.Dragging(model);
            return Message.match(message, {
                Started: ({ pointer }) => $.set(Model.cases.Dragging.make({ grabOffset: Point.subtract(pointer, origin), result: { position: origin, targetId: Option.none(), guides: [] } })).send(PanZoomArea.Key, PanZoomArea.Message.Pinned({ ids })),
                Dragged: ({ pointer, scale, autoPanVelocity }) => {
                    const { grabOffset, result } = isDragging ? model : { grabOffset: Point.zero, result: { targetId: Option.none<string>() } };
                    const position = Point.subtract(pointer, grabOffset);
                    const next = snapping === undefined ? { position, targetId: Option.none<string>(), guides: [] } : Snapping.resolve(snapping, { position, size: box.size, scale, excludedIds: ids, targetId: result.targetId });
                    return isDragging
                        ? $.set(Model.cases.Dragging.make({ grabOffset, result: next }))
                              .emit(Events.Dragged({ ids, delta: Point.subtract(next.position, origin) }))
                              .send(PanZoomArea.Key, PanZoomArea.Message.AutoPanned({ velocity: autoPanVelocity }))
                        : $.set(model);
                },
                Ended: () => {
                    const { position, targetId } = isDragging ? model.result : { position: origin, targetId: Option.none<string>() };
                    const delta = Point.subtract(position, origin);
                    return Point.distance(delta, Point.zero) > 0 ? released.emit(Events.Moved({ ids, delta, targetId })) : released;
                },
                Cancelled: () => (isDragging ? released : $.set(model)),
                PressedArrow: ({ direction, delta }) => (isDragging ? $.set(model) : $.set(model).emit(Events.Moved({ ids, delta: snapping !== undefined && Snapping.guards.Lattice(snapping) ? Point.of(direction.x * snapping.x, direction.y * snapping.y) : delta, targetId: Option.none() }))),
            });
        },
        parts: (p, model) => {
            const { label, threshold, step, largeStep, autoPan, disabled = false } = p.props;
            const isDragging = Model.guards.Dragging(model);
            const box = isDragging ? Box.make({ ...p.props.box, ...model.result.position }) : p.props.box;
            return {
                box,
                isDragging,
                targetId: isDragging ? model.result.targetId : Option.none<string>(),
                guides: Array.map(isDragging ? model.result.guides : [], ({ axis, position, start, end }): Html.Attributes => ({
                    'data-pan-zoom-guide': axis,
                    'aria-hidden': 'true',
                    style: `inset:0 auto auto 0;${{ x: `inline-size:calc(1px/var(--pan-zoom-scale));block-size:${end - start}px;transform:translate(${position}px,${start}px)`, y: `inline-size:${end - start}px;block-size:calc(1px/var(--pan-zoom-scale));transform:translate(${start}px,${position}px)` }[axis]}`,
                })),
                item: p.part('div', (b) => b.attrs(PanZoomArea.place(PanZoomArea.Placement.cases.Bounds.make({ box }))).attr('data-dragging', isDragging ? '' : undefined)),
                handle: p.part('button', (b) => b.attrs({ type: 'button', 'aria-label': label, 'aria-disabled': disabled ? 'true' : undefined, 'data-pan-zoom-handle': '' }).onMount(Handle({ move: { disabled, ...(threshold !== undefined && { threshold }) }, autoPan, step, largeStep }))),
            };
        },
    }),
    { Options, Events },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { MoveHandle };
