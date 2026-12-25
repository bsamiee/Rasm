import { Effect, MutableRef, Option, Queue, Schema, Stream } from 'effect';
import { Mount } from 'effect/ui';
import { addPinchListeners, motionValue, PanSession, type PinchInfo } from 'motion-dom';

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Options = Schema.Struct({ pan: Schema.optionalKey(Schema.Boolean), threshold: Schema.optionalKey(Schema.Finite), wheel: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))) });

const Change = Schema.Struct({ origin: Point, factor: Schema.Finite, delta: Point });

const Event = Schema.TaggedUnion({ Previewed: { change: Schema.Option(Change) }, Committed: { change: Change } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<typeof Event.Type> =>
    Stream.switchMap(changes, ({ pan = true, threshold = 1, wheel = 1 }) =>
        Stream.callback<typeof Event.Type>(
            Effect.fnUntraced(function* (events) {
                const signal = yield* Effect.abortSignal;
                const session = MutableRef.make<PanSession | undefined>(undefined);
                const pending = MutableRef.make(Option.none<typeof Change.Type>());
                const { touchAction } = node.style;
                const scrolls = touchAction === '' ? 'pan-x pan-y' : touchAction;
                const taken = pan ? 'none' : scrolls;
                const preview = (start: typeof Point.Type, delta: typeof Point.Type, factor: number) => {
                    const { left, top } = node.getBoundingClientRect();
                    const change = MutableRef.setAndGet(pending, Option.some(Change.make({ origin: { x: start.x - left, y: start.y - top }, factor, delta: { x: delta.x, y: delta.y } })));
                    Queue.offerUnsafe(events, Event.cases.Previewed.make({ change }));
                };
                const settle = (cancelled: boolean) => {
                    MutableRef.getAndSet(session, undefined)?.end();
                    pending.pipe(
                        MutableRef.getAndSet(Option.none()),
                        Option.map((change) => Queue.offerAllUnsafe(events, [Event.cases.Previewed.make({ change: Option.none() }), ...(cancelled ? [] : [Event.cases.Committed.make({ change })])])),
                    );
                };
                const pinch = ({ type }: globalThis.Event, { point, offset, scale }: PinchInfo) => (type === 'wheel' ? preview(point, { x: 0, y: 0 }, scale ** wheel) : preview({ x: point.x - offset.x, y: point.y - offset.y }, offset, scale));
                yield* Effect.acquireRelease(
                    Effect.sync(() => {
                        node.style.setProperty('touch-action', taken);
                        return addPinchListeners(
                            node,
                            () => [motionValue(1), motionValue(0), motionValue(0), motionValue(0)],
                            () => ({ rotate: false, pan: false, elastic: 0 }),
                            () => {
                                settle(false);
                                return { onPinch: pinch, onComplete: ({ type }) => settle(type === 'pointercancel') };
                            },
                        );
                    }),
                    (remove) =>
                        Effect.sync(() => {
                            remove();
                            settle(true);
                            node.style.setProperty('touch-action', node.style.touchAction === taken ? touchAction : node.style.touchAction);
                        }),
                );
                node.addEventListener(
                    'pointerdown',
                    (down) => {
                        MutableRef.update(session, (held) =>
                            pan && down.isPrimary && down.button === 0
                                ? new PanSession(down, { onMove: (_, { offset }) => preview({ x: down.clientX, y: down.clientY }, offset, 1), onEnd: ({ type }) => settle(type === 'pointercancel') }, { element: node, distanceThreshold: threshold, contextWindow: node.ownerDocument.defaultView })
                                : held,
                        );
                    },
                    { signal },
                );
            }),
        ),
    );

const PanZoom = Object.assign(Mount.makeStream('PanZoom', { args: Options }, stream), { Options, Change, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PanZoom };
