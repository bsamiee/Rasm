import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { arrowDirection } from '@rasm/web-interaction/keyboard/arrow-direction';
import { Move } from '@rasm/web-interaction/pointer/move';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { Array, Effect, Filter, MutableRef, Number, Option, Record, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { PanZoomArea } from '#/pan-zoom/area';
import { Snapping } from '#/pan-zoom/snapping';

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

const Handle = Mount.makeStream('MoveHandle', { args: { move: Move.Args, ...Struct.pick(Options.fields, ['autoPan', 'step', 'largeStep']) } }, (node: HTMLElement, initial, changes) => {
    const latest = MutableRef.make(initial);
    const pointer = MutableRef.make(Option.none<Point>());
    const viewport = node.closest('[data-pan-zoom-area]');
    const plane = new CoordinateSpace(node.closest<HTMLElement>('[data-pan-zoom-plane]') ?? node.ownerDocument.body);
    const toPlane = (client: DOMPointInit, matrix = plane.fromClient()) => {
        const { x, y } = matrix.transformPoint(client);
        return Point.of(x, y);
    };
    const autoPanVelocity = ({ x, y }: Point) => {
        const { margin, speed } = MutableRef.get(latest).autoPan;
        const { left, right, top, bottom } = viewport?.getBoundingClientRect() ?? new DOMRect();
        const depth = (distance: number) => Number.clamp((margin - distance) / margin, { minimum: 0, maximum: 1 });
        return viewport === null || margin === 0 ? Point.zero : Point.scale(Point.of(depth(right - x) - depth(x - left), depth(bottom - y) - depth(y - top)), speed);
    };
    const readDrag = (client: Point) => {
        const matrix = plane.fromClient();
        return Message.Dragged({ pointer: toPlane(client, matrix), scale: 1 / Math.hypot(matrix.a, matrix.b), autoPanVelocity: autoPanVelocity(client) });
    };
    const active = Move.Event.isAnyOf(['Started', 'Moved']);
    const moves = changes.pipe(
        Stream.tap((next) => Effect.sync(() => MutableRef.set(latest, next))),
        Stream.map(Struct.get('move')),
        Stream.changesWith(Schema.toEquivalence(Move.Args)),
        (args) => Move.stream(node, initial.move, args),
        Stream.map((event) => {
            MutableRef.set(pointer, active(event) ? Option.some(Point.of(event.x, event.y)) : Option.none());
            return Move.Event.matchOrElse(event, { Started: (client) => Message.Started({ pointer: toPlane(client) }), Moved: readDrag, Ended: () => Message.Ended(), Cancelled: () => Message.Cancelled() }, () => undefined);
        }),
        Stream.filter((message) => message !== undefined),
    );
    const keys = SynchronousStream.listen<typeof Message.Type>((send) =>
        Effect.map(Effect.abortSignal, (signal) => {
            node.addEventListener(
                'keydown',
                (event) => {
                    const { step, largeStep, move } = MutableRef.get(latest);
                    Record.get(arrowDirection, event.key).pipe(
                        Option.filter(() => move.disabled !== true && !event.ctrlKey && !event.metaKey && !event.altKey),
                        Option.map((direction) => {
                            event.preventDefault();
                            const delta = toPlane({ ...Point.scale(direction, event.shiftKey ? largeStep : step), w: 0 });
                            return Message.PressedArrow({ direction, delta });
                        }),
                        Option.map(send),
                    );
                },
                { signal },
            );
        }),
    );
    const panning = Stream.filterMap(
        plane.changes,
        Filter.fromPredicateOption(() => Option.map(MutableRef.get(pointer), readDrag)),
    );
    return SynchronousStream.merge<typeof Message.Type>([SynchronousStream.unwrap(keys), moves, panning]);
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
                Dragged: ({ pointer, scale, autoPanVelocity }) =>
                    Model.match(model, {
                        Idle: () => $.set(model),
                        Dragging: ({ grabOffset, result }) => {
                            const position = Point.subtract(pointer, grabOffset);
                            const next = snapping === undefined ? { position, targetId: Option.none<string>(), guides: [] } : Snapping.resolve(snapping, { position, size: box.size, scale, excludedIds: ids, targetId: result.targetId });
                            return $.set(Model.cases.Dragging.make({ grabOffset, result: next }))
                                .emit(Events.Dragged({ ids, delta: Point.subtract(next.position, origin) }))
                                .send(PanZoomArea.Key, PanZoomArea.Message.AutoPanned({ velocity: autoPanVelocity }));
                        },
                    }),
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
