import { Effect, MutableRef, Option, Queue, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { addPinchListeners, motionValue, PanSession, type PinchInfo } from 'motion-dom';
import { Axis } from '#/gestures/axis';

// --- [VALUES] --------------------------------------------------------------------------

const LINE_HEIGHT = 16;

const WHEEL_DISTANCE = 100;

// --- [TYPES] ---------------------------------------------------------------------------

const Pointer = Schema.Literals(['mouse', 'pen', 'touch']);

const Options = Schema.Struct({
    pan: Schema.optionalKey(Schema.Boolean),
    rotate: Schema.optionalKey(Schema.Boolean),
    scroll: Schema.optionalKey(Schema.Struct({ x: Axis.Limits, y: Axis.Limits })),
    pointers: Pointer.pipe(Schema.Array, Schema.optionalKey),
    except: Schema.optionalKey(Schema.String),
    threshold: Schema.optionalKey(Schema.Finite),
    wheel: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    disabled: Schema.optionalKey(Schema.Boolean),
});

const Still = Axis.Point.pipe(Schema.withConstructorDefault(Effect.succeed(Axis.origin)));

const Change = Schema.Struct({ origin: Axis.Point, delta: Still, factor: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(1))), angle: Schema.Finite.pipe(Schema.withConstructorDefault(Effect.succeed(0))), velocity: Still });

const Event = Schema.TaggedUnion({ Previewed: { change: Change }, Committed: { change: Change }, Cancelled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const join = (first: typeof Change.Type, { origin, delta, factor }: typeof Change.Type) => Change.make({ origin: first.origin, factor: first.factor * factor, delta: Axis.both((axis) => origin[axis] + delta[axis] + factor * (first.origin[axis] + first.delta[axis] - origin[axis]) - first.origin[axis]) });

const hasRoom = (delta: number, { minimum = -Infinity, maximum = Infinity }: typeof Axis.Limits.Type) => (delta > 0 && maximum > 0) || (delta < 0 && minimum < 0);

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.callback<typeof Event.Type>(
        Effect.fnUntraced(function* (events) {
            const signal = yield* Effect.abortSignal;
            const latest = MutableRef.make(args);
            const session = MutableRef.make<PanSession | undefined>(undefined);
            const pending = MutableRef.make(Option.none<typeof Change.Type>());
            const scrolling = MutableRef.make(Option.none<boolean>());
            const { touchAction } = node.style;
            const scrolls = touchAction === '' ? 'pan-x pan-y' : touchAction;
            const local = (x: number, y: number) => {
                const { left, top } = node.getBoundingClientRect();
                return { x: x - left, y: y - top };
            };
            const preview = (change: typeof Change.Type) => {
                MutableRef.set(pending, Option.some(change));
                Queue.offerUnsafe(events, Event.cases.Previewed.make({ change }));
            };
            const end = (cancelled = false) => {
                MutableRef.getAndSet(session, undefined)?.end();
                MutableRef.set(scrolling, Option.none());
                pending.pipe(
                    MutableRef.getAndSet(Option.none()),
                    Option.map((change) => Queue.offerUnsafe(events, cancelled ? Event.cases.Cancelled.make({}) : Event.cases.Committed.make({ change }))),
                );
            };
            const pinch = ({ type }: globalThis.Event, { point, offset, scale, rotate }: PinchInfo) => {
                const { wheel = 1, rotate: rotates = false } = MutableRef.get(latest);
                const factor = type === 'wheel' ? scale ** wheel : scale;
                preview(Change.make({ origin: local(point.x - offset.x, point.y - offset.y), delta: offset, factor, angle: rotates ? (rotate * Math.PI) / 180 : 0 }));
            };
            const press = (down: PointerEvent) => {
                end();
                const pan = new PanSession(
                    down,
                    {
                        onMove: (_, { offset, velocity }) => preview(Change.make({ origin: local(down.clientX, down.clientY), delta: offset, velocity })),
                        onEnd: (up, { velocity }) => {
                            pending.pipe(MutableRef.update(Option.map((change) => ({ ...change, velocity: Axis.thrown(pan, up, velocity) }))));
                            end(up.type === 'pointercancel');
                        },
                    },
                    { element: node, distanceThreshold: MutableRef.get(latest).threshold ?? 3, contextWindow: node.ownerDocument.defaultView },
                );
                return pan;
            };
            const canPan = ({ target, isPrimary, button, pointerType }: PointerEvent) => {
                const { pan = true, pointers = Pointer.literals, except, disabled = false } = MutableRef.get(latest);
                return pan && !disabled && isPrimary && button === 0 && pointers.some((pointer) => pointer === pointerType) && (except === undefined || !(target instanceof Element) || target.closest(except) === null);
            };
            yield* Effect.acquireRelease(
                Effect.sync(() =>
                    addPinchListeners(
                        node,
                        () => [motionValue(1), motionValue(0), motionValue(0), motionValue(0)],
                        () => MutableRef.get(latest).disabled !== true && { rotate: false, pan: false, elastic: 0 },
                        () => {
                            end();
                            return { onPinch: pinch, onComplete: ({ type }) => end(type === 'pointercancel') };
                        },
                    ),
                ),
                (remove) =>
                    Effect.sync(() => {
                        remove();
                        end(true);
                        node.style.setProperty('touch-action', touchAction);
                    }),
            );
            node.addEventListener(
                'pointerdown',
                (down) => {
                    MutableRef.update(session, (held) => (canPan(down) ? press(down) : held));
                },
                { signal },
            );
            node.addEventListener(
                'wheel',
                (event) => {
                    const { scroll, wheel = 1, disabled = false } = MutableRef.get(latest);
                    const unit = [1, LINE_HEIGHT, node.clientHeight][event.deltaMode] ?? 1;
                    const delta = { x: -event.deltaX * unit, y: -event.deltaY * unit };
                    const starts = !disabled && pending.pipe(MutableRef.get, Option.isNone) && (event.metaKey || (scroll !== undefined && (hasRoom(delta.x, scroll.x) || hasRoom(delta.y, scroll.y))));
                    const taken = !event.ctrlKey && scrolling.pipe(MutableRef.updateAndGet(Option.orElseSome(() => starts)), Option.contains(true));
                    const change = Change.make({ origin: local(event.clientX, event.clientY), ...(event.metaKey ? { factor: Math.exp((delta.y * wheel) / WHEEL_DISTANCE) } : { delta }) });
                    if (taken) {
                        event.preventDefault();
                        pending.pipe(MutableRef.get, Option.match({ onNone: () => change, onSome: (held) => join(held, change) }), preview);
                    }
                },
                { signal, passive: false },
            );
            yield* Stream.fromEventListener(node, 'wheel', { passive: true }).pipe(
                Stream.debounce('150 millis'),
                Stream.filter(() => scrolling.pipe(MutableRef.getAndSet(Option.none()), Option.contains(true))),
                Stream.runForEach(() => Effect.sync(end)),
                Effect.forkScoped,
            );
            yield* changes.pipe(
                Stream.runForEach((next) =>
                    Effect.sync(() => {
                        const { pan = true, disabled = false } = MutableRef.setAndGet(latest, next);
                        const taken = pan ? 'none' : scrolls;
                        node.style.setProperty('touch-action', disabled ? touchAction : taken);
                        if (disabled) {
                            end(true);
                        }
                    }),
                ),
                Effect.forkScoped,
            );
        }),
    );

const PanZoom = Object.assign(Mount.makeStream('PanZoom', { args: Options }, stream), { Options, Change, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoom };
