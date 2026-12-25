import { Array, Effect, MutableRef, Number, Option, Order, Queue, Record, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { calcGeneratorDuration, distance2D, generateLinearEasing, inertia, PanSession } from 'motion-dom';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const ORIGIN = { x: 0, y: 0 };

const SCROLLS = { x: 'pan-y', y: 'pan-x', dominant: 'none' };

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Limits = Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite) });

const Bounds = Schema.TaggedUnion({ Box: { x: Limits, y: Limits }, Within: { selector: Schema.String } });

const Rest = Schema.TaggedUnion({ Origin: {}, Grid: { step: Point }, Nearest: { points: Schema.NonEmptyArray(Point) } });

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const Options = Schema.Struct({
    offset: Schema.optionalKey(Point),
    axis: Schema.optionalKey(Schema.Literals(['x', 'y', 'dominant'])),
    threshold: Schema.optionalKey(Schema.Finite),
    bounds: Schema.optionalKey(Bounds),
    resistance: Schema.optionalKey(Schema.Struct({ stiffness: Positive, limit: Positive })),
    momentum: Schema.optionalKey(Schema.Struct({ power: Schema.Finite, timeConstant: Positive })),
    rest: Schema.optionalKey(Rest),
    disabled: Schema.optionalKey(Schema.Boolean),
});

const Event = Schema.TaggedUnion({ Started: {}, Released: { offset: Point, velocity: Point, target: Point }, Settled: { offset: Point }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const axes = <A>(f: (axis: 'x' | 'y') => A) => ({ x: f('x'), y: f('y') });

const resist = (value: number, { minimum = -Infinity, maximum = Infinity }: typeof Limits.Type, { stiffness, limit }: NonNullable<(typeof Options.Type)['resistance']>) => {
    const inside = Number.clamp(value, { minimum, maximum });
    const beyond = value - inside;
    return inside + beyond / (stiffness + Math.abs(beyond) / limit);
};

const limitsOf = (node: HTMLElement, offset: typeof Point.Type, bounds: (typeof Options.Type)['bounds']): { readonly x: typeof Limits.Type; readonly y: typeof Limits.Type } =>
    bounds === undefined
        ? { x: {}, y: {} }
        : Bounds.match(bounds, {
              Box: ({ x, y }) => ({ x, y }),
              Within: ({ selector }) => {
                  const box = node.getBoundingClientRect();
                  const frame = node.closest(selector)?.getBoundingClientRect() ?? box;
                  return { x: { minimum: offset.x + frame.left - box.left, maximum: offset.x + frame.right - box.right }, y: { minimum: offset.y + frame.top - box.top, maximum: offset.y + frame.bottom - box.bottom } };
              },
          });

const restOf = (ideal: typeof Point.Type, rest: (typeof Options.Type)['rest']) =>
    rest === undefined
        ? ideal
        : Rest.match(rest, {
              Origin: () => ORIGIN,
              Grid: ({ step }) => axes((axis) => Math.round(ideal[axis] / step[axis]) * step[axis]),
              Nearest: ({ points }) =>
                  Array.min(
                      points,
                      Order.mapInput(Number.Order, (point: typeof Point.Type) => distance2D(point, ideal)),
                  ),
          });

const land = ({ from, to, velocity, limits, momentum }: { readonly from: number; readonly to: number; readonly velocity: number; readonly limits: typeof Limits.Type; readonly momentum: (typeof Options.Type)['momentum'] }) => {
    const glide = inertia({ ...momentum, keyframes: [from], velocity, modifyTarget: () => to, ...Record.getSomes({ min: Option.fromUndefinedOr(limits.minimum), max: Option.fromUndefinedOr(limits.maximum) }) });
    const duration = calcGeneratorDuration(glide, 1);
    const end = glide.next(duration).value;
    return { end, duration, easing: generateLinearEasing((progress) => (end === from ? 1 : (glide.next(progress * duration).value - from) / (end - from)), duration) };
};

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.callback<typeof Event.Type>(
        Effect.fnUntraced(function* (events) {
            const signal = yield* Effect.abortSignal;
            const latest = MutableRef.make(args);
            const aim = MutableRef.make<typeof Point.Type>(args.offset ?? ORIGIN);
            const flights = MutableRef.make<readonly Animation[]>([]);
            const held = MutableRef.make<readonly { readonly session: PanSession; readonly start: typeof Point.Type }[]>([]);
            const place = (offset: typeof Point.Type) =>
                Object.entries(offset).forEach(([axis, value]) => {
                    node.style.setProperty(`--drag-${axis}`, `${value}px`);
                });
            const stop = () => {
                const style = getComputedStyle(node);
                const offset = axes((axis) => globalThis.Number.parseFloat(style.getPropertyValue(`--drag-${axis}`) || '0'));
                MutableRef.getAndSet(flights, []).forEach((flight) => flight.cancel());
                place(offset);
                return offset;
            };
            const fly = (from: typeof Point.Type, to: typeof Point.Type, timing: { readonly x: KeyframeAnimationOptions; readonly y: KeyframeAnimationOptions }) => {
                aim.pipe(MutableRef.setAndGet(to), place);
                const moving = axes((axis) => node.animate({ [`--drag-${axis}`]: [`${from[axis]}px`, `${to[axis]}px`] }, timing[axis]));
                MutableRef.set(flights, Object.values(moving));
                moving[Number.isGreaterThan(globalThis.Number(timing.x.duration), globalThis.Number(timing.y.duration)) ? 'x' : 'y'].addEventListener('finish', () => {
                    Queue.offerUnsafe(events, Event.cases.Settled.make({ offset: to }));
                });
            };
            const ease = (to: typeof Point.Type) =>
                fly(
                    stop(),
                    to,
                    axes(() => MotionToken.timing(node, 'spatial')),
                );
            const cancel = () =>
                MutableRef.getAndSet(held, []).forEach(({ session, start }) => {
                    session.end();
                    node.toggleAttribute('data-dragging', false);
                    Queue.offerUnsafe(events, Event.cases.Cancelled.make({}));
                    ease(start);
                });
            const press = (down: PointerEvent) => {
                const { axis: along, threshold = 3, bounds, resistance = { stiffness: 1.8, limit: 200 }, momentum, rest } = MutableRef.get(latest);
                const start = stop();
                const limits = limitsOf(node, start, bounds);
                const open = MutableRef.make(axes(() => true));
                const at = (offset: typeof Point.Type) => axes((axis) => (MutableRef.get(open)[axis] ? resist(start[axis] + offset[axis], limits[axis], resistance) : start[axis]));
                const session = new PanSession(
                    down,
                    {
                        onStart: (_, { offset }) => {
                            const dominant = Math.abs(offset.x) >= Math.abs(offset.y) ? 'x' : 'y';
                            const free = along === 'dominant' ? dominant : along;
                            MutableRef.set(
                                open,
                                axes((axis) => free === undefined || free === axis),
                            );
                            node.toggleAttribute('data-dragging', true);
                            Queue.offerUnsafe(events, Event.cases.Started.make({}));
                        },
                        onMove: (_, { offset }) => place(at(offset)),
                        onEnd: ({ type }, info) => {
                            const from = at(info.offset);
                            const velocity = axes((axis) => (MutableRef.get(open)[axis] ? info.velocity[axis] : 0));
                            const ideal = axes((axis) => from[axis] + (momentum?.power ?? 0.8) * velocity[axis]);
                            const to = restOf(ideal, rest);
                            const landings = axes((axis) => land({ from: from[axis], to: to[axis], velocity: velocity[axis], limits: limits[axis], momentum }));
                            const target = axes((axis) => landings[axis].end);
                            const release = () => {
                                MutableRef.set(held, []);
                                node.toggleAttribute('data-dragging', false);
                                Queue.offerUnsafe(events, Event.cases.Released.make({ offset: from, velocity, target }));
                                fly(
                                    from,
                                    target,
                                    axes((axis) => (MotionToken.hasTravel(node) ? landings[axis] : { duration: 0 })),
                                );
                            };
                            const finish = type === 'pointercancel' ? cancel : release;
                            finish();
                        },
                    },
                    { element: node, distanceThreshold: threshold, contextWindow: node.ownerDocument.defaultView },
                );
                return { session, start };
            };
            yield* Effect.addFinalizer(() =>
                Effect.sync(() => {
                    MutableRef.get(held).forEach(({ session }) => session.end());
                    node.style.removeProperty('touch-action');
                }),
            );
            aim.pipe(MutableRef.get, place);
            node.addEventListener(
                'pointerdown',
                (down) => {
                    MutableRef.update(held, (current) => (down.isPrimary && down.button === 0 && MutableRef.get(latest).disabled !== true ? [press(down)] : current));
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
                Stream.tap((next) =>
                    Effect.sync(() => {
                        MutableRef.set(latest, next);
                        node.style.setProperty('touch-action', SCROLLS[next.axis ?? 'dominant']);
                    }),
                ),
                Stream.runForEach(({ offset }) => Effect.sync(() => (offset === undefined || distance2D(offset, MutableRef.get(aim)) === 0 ? undefined : ease(offset)))),
                Effect.forkScoped,
            );
        }),
    );

const Drag = Object.assign(Mount.makeStream('Drag', { args: Options }, stream), { Options, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Drag };
