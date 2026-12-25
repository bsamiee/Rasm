import { Duration, Effect, MutableRef, Number, Queue, Schema, Stream, Struct } from 'effect';
import { Mount } from 'effect/ui';
import { distance2D, PanSession } from 'motion-dom';
import { Axis } from '#/gestures/axis';
import { Snap } from '#/gestures/snap';
import { Momentum } from '#/momentum';
import { RubberBand } from '#/rubber-band';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const FREE = Snap.cases.Detents.make({ at: [] });

const SCROLLS = { x: 'pan-y', y: 'pan-x', dominant: 'none' };

// --- [TYPES] ---------------------------------------------------------------------------

const Bounds = Schema.TaggedUnion({ Box: { x: Axis.Limits, y: Axis.Limits }, Within: { selector: Schema.String } });

const Options = Schema.Struct({
    offset: Schema.optionalKey(Axis.Point),
    axis: Schema.optionalKey(Schema.Literals(['x', 'y', 'dominant'])),
    handle: Schema.optionalKey(Schema.String),
    threshold: Schema.optionalKey(Schema.Finite),
    bounds: Schema.optionalKey(Bounds),
    rubberBand: Schema.optionalKey(RubberBand),
    momentum: Schema.optionalKey(Schema.Struct(Struct.pick(Momentum.fields, ['deceleration', 'longest']))),
    snap: Schema.optionalKey(Schema.Struct({ x: Schema.optionalKey(Snap), y: Schema.optionalKey(Snap) })),
    disabled: Schema.optionalKey(Schema.Boolean),
});

const Event = Schema.TaggedUnion({ Started: {}, Released: { offset: Axis.Point, velocity: Axis.Point, target: Axis.Point }, Settled: { offset: Axis.Point }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const frameOf = (node: HTMLElement, shown: typeof Axis.Point.Type, bounds: (typeof Options.Type)['bounds']): { readonly limits: Readonly<Record<'x' | 'y', typeof Axis.Limits.Type>>; readonly extent: typeof Axis.Point.Type } => {
    const box = node.getBoundingClientRect();
    const frame = (Bounds.guards.Within(bounds) ? node.closest(bounds.selector) : node.parentElement)?.getBoundingClientRect() ?? box;
    const inside = { x: { minimum: shown.x + frame.left - box.left, maximum: shown.x + frame.right - box.right }, y: { minimum: shown.y + frame.top - box.top, maximum: shown.y + frame.bottom - box.bottom } };
    return { limits: bounds === undefined ? { x: {}, y: {} } : Bounds.match(bounds, { Box: Struct.pick(['x', 'y']), Within: () => inside }), extent: { x: frame.width, y: frame.height } };
};

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.callback<typeof Event.Type>(
        Effect.fnUntraced(function* (events) {
            const signal = yield* Effect.abortSignal;
            const latest = MutableRef.make(args);
            const aim = MutableRef.make<typeof Axis.Point.Type>(args.offset ?? Axis.origin);
            const flights = MutableRef.make<readonly Animation[]>([]);
            const held = MutableRef.make<readonly { readonly session: PanSession; readonly shown: typeof Axis.Point.Type }[]>([]);
            const grips = () => {
                const { handle } = MutableRef.get(latest);
                return handle === undefined ? [node] : [...node.querySelectorAll<HTMLElement>(handle)];
            };
            const place = (offset: typeof Axis.Point.Type) =>
                Object.entries(offset).forEach(([axis, value]) => {
                    node.style.setProperty(`--drag-${axis}`, `${value}px`);
                });
            const stop = () => {
                const style = getComputedStyle(node);
                const shown = Axis.both((axis) => globalThis.Number.parseFloat(style.getPropertyValue(`--drag-${axis}`) || '0'));
                MutableRef.getAndSet(flights, []).forEach((flight) => flight.cancel());
                place(shown);
                return shown;
            };
            const fly = (to: typeof Axis.Point.Type, paths: Readonly<Record<'x' | 'y', { readonly offsets: readonly number[]; readonly timing: KeyframeAnimationOptions }>>) => {
                aim.pipe(MutableRef.setAndGet(to), place);
                const moving = Axis.both((axis) => node.animate({ [`--drag-${axis}`]: paths[axis].offsets.map((offset) => `${offset}px`) }, paths[axis].timing));
                MutableRef.set(flights, Object.values(moving));
                moving[Number.isGreaterThan(globalThis.Number(paths.x.timing.duration), globalThis.Number(paths.y.timing.duration)) ? 'x' : 'y'].addEventListener('finish', () => {
                    Queue.offerUnsafe(events, Event.cases.Settled.make({ offset: to }));
                });
            };
            const ease = (to: typeof Axis.Point.Type) => {
                const shown = stop();
                const timing = MotionToken.timing(node, 'spatial');
                fly(
                    to,
                    Axis.both((axis) => ({ offsets: [shown[axis], to[axis]], timing })),
                );
            };
            const cancel = () =>
                MutableRef.getAndSet(held, []).forEach(({ session, shown }) => {
                    session.end();
                    if (node.matches('[data-dragging]')) {
                        node.toggleAttribute('data-dragging', false);
                        Queue.offerUnsafe(events, Event.cases.Cancelled.make({}));
                        ease(shown);
                    }
                });
            const press = (down: PointerEvent) => {
                const { axis: along, threshold = 3, bounds, rubberBand = RubberBand.make({ resistance: 0.55 }), momentum, snap } = MutableRef.get(latest);
                const shown = stop();
                const { limits, extent } = frameOf(node, shown, bounds);
                const start = Axis.both((axis) => {
                    const { minimum = -Infinity, maximum = Infinity } = limits[axis];
                    const inside = Number.clamp(shown[axis], { minimum, maximum });
                    return inside + rubberBand.overscroll(shown[axis] - inside, extent[axis]);
                });
                const places = { x: FREE, y: FREE, ...snap };
                const open = MutableRef.make(Axis.both(() => true));
                const pull = (offset: typeof Axis.Point.Type) => Axis.both((axis) => rubberBand.within(start[axis] + (MutableRef.get(open)[axis] ? offset[axis] : 0), limits[axis], extent[axis]));
                const release = (info: { readonly offset: typeof Axis.Point.Type; readonly velocity: typeof Axis.Point.Type }) => {
                    const travels = MotionToken.hasTravel(node);
                    const shortest = Duration.millis(MotionToken.timing(node, 'spatial').duration);
                    const pulled = pull(info.offset);
                    const offset = Axis.both((axis) => pulled[axis].value);
                    const velocity = Axis.both((axis) => (travels && MutableRef.get(open)[axis] ? info.velocity[axis] * pulled[axis].derivative : 0));
                    const target = Axis.both((axis) => Snap.resolve(places[axis], offset[axis] + Momentum.make({ ...momentum, velocity: velocity[axis] }).distance, limits[axis]));
                    MutableRef.set(held, []);
                    node.toggleAttribute('data-dragging', false);
                    Queue.offerUnsafe(events, Event.cases.Released.make({ offset, velocity, target }));
                    fly(
                        target,
                        Axis.both((axis) => {
                            const glide = Momentum.make({ ...momentum, velocity: velocity[axis], shortest, landing: target[axis] - offset[axis] });
                            return { offsets: glide.offsets.map((moved) => offset[axis] + moved), timing: { duration: Duration.toMillis(glide.duration) } };
                        }),
                    );
                };
                const session = new PanSession(
                    down,
                    {
                        onStart: (_, { offset }) => {
                            const dominant = Math.abs(offset.x) >= Math.abs(offset.y) ? 'x' : 'y';
                            const free = along === 'dominant' ? dominant : along;
                            MutableRef.set(
                                open,
                                Axis.both((axis) => free === undefined || free === axis),
                            );
                            node.toggleAttribute('data-dragging', true);
                            Queue.offerUnsafe(events, Event.cases.Started.make({}));
                        },
                        onMove: (_, { offset }) => {
                            const pulled = pull(offset);
                            place(Axis.both((axis) => pulled[axis].value));
                        },
                        onEnd: (up, { offset, velocity }) => {
                            const finish = up.type === 'pointercancel' ? cancel : () => release({ offset, velocity: Axis.thrown(session, up, velocity) });
                            finish();
                        },
                        resumeAnimation: () => {
                            const goal = MutableRef.get(aim);
                            MutableRef.set(held, []);
                            if (distance2D(shown, goal) > 0) {
                                ease(goal);
                            }
                        },
                    },
                    { element: node, distanceThreshold: threshold, contextWindow: node.ownerDocument.defaultView },
                );
                return { session, shown };
            };
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    MutableRef.get(held).forEach(({ session }) => session.end());
                    grips().forEach((grip) => {
                        grip.style.removeProperty('touch-action');
                    });
                }),
            );
            aim.pipe(MutableRef.get, place);
            node.addEventListener(
                'pointerdown',
                (down) => {
                    const starts = down.isPrimary && down.button === 0 && MutableRef.get(latest).disabled !== true && grips().some((grip) => down.composedPath().includes(grip));
                    MutableRef.update(held, (current) => (starts ? [press(down)] : current));
                },
                { signal },
            );
            node.ownerDocument.addEventListener(
                'keydown',
                (event) => {
                    if (event.key === 'Escape' && node.matches('[data-dragging]')) {
                        event.preventDefault();
                        cancel();
                    }
                },
                { signal, capture: true },
            );
            yield* changes.pipe(
                Stream.runForEach((next) =>
                    Effect.sync(() => {
                        const { offset, axis = 'dominant', disabled = false } = MutableRef.setAndGet(latest, next);
                        grips().forEach((grip) => grip.style.setProperty('touch-action', disabled ? '' : SCROLLS[axis]));
                        if (disabled) {
                            cancel();
                        }
                        if (offset !== undefined && distance2D(offset, MutableRef.get(aim)) > 0) {
                            ease(offset);
                        }
                    }),
                ),
                Effect.forkScoped,
            );
        }),
    );

const Drag = Object.assign(Mount.makeStream('Drag', { args: Options }, stream), { Options, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drag };
