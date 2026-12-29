import type { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Array, Chunk, Effect, Function, MutableRef, Record, Result, Schema } from 'effect';
import { Renderer } from 'effect/ui';
import { distance2D, type PanInfo, PanSession } from 'motion-dom';

// --- [TYPES] ---------------------------------------------------------------------------

const Point = Schema.Struct({ x: Schema.Finite, y: Schema.Finite });

const Pointer = Schema.Literals(['mouse', 'pen', 'touch']);

const Args = Schema.Struct({
    axis: Schema.optionalKey(Schema.Literals(['x', 'y', 'dominant'])),
    handle: Schema.optionalKey(Schema.String),
    ignore: Schema.optionalKey(Schema.String),
    pointerTypes: Pointer.pipe(Schema.Array, Schema.optionalKey),
    threshold: Schema.optionalKey(Schema.Finite),
    disabled: Schema.optionalKey(Schema.Boolean),
});

interface Press {
    readonly onStart?: (slack: typeof Point.Type) => void;
    readonly onMove: (pan: PanInfo) => void;
    readonly onRelease: (pan: PanInfo) => void;
    readonly onCancel: (hasMoved: boolean) => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canStart = (node: HTMLElement, event: PointerEvent, { handle, ignore, pointerTypes = Pointer.literals, disabled = false }: typeof Args.Type) => {
    const path = event.composedPath();
    const elements = path.slice(0, path.indexOf(node) + 1).filter((element) => element instanceof Element);
    const matches = (selector: string) => elements.some((element) => element.matches(selector));
    return !disabled && event.button === 0 && pointerTypes.some((pointerType) => pointerType === event.pointerType) && (handle === undefined || matches(handle)) && (ignore === undefined || !matches(ignore));
};

const consume = (event: globalThis.Event, isOwn: boolean) => {
    const ownEvent = isOwn ? event : undefined;
    ownEvent?.preventDefault();
    ownEvent?.stopImmediatePropagation();
};

const toLocal = (space: CoordinateSpace, point: DOMPointInit): typeof Point.Type => {
    const { x, y } = space.fromClient().transformPoint(point);
    return { x, y };
};

const Pan = Object.assign(Args, {
    Point,
    canStart,
    toLocal,
    listen: Effect.fnUntraced(function* ({
        node,
        space,
        latest,
        press,
        canPinch = Function.constFalse,
        isActive = () => node.matches('[data-dragging]'),
        onHalt = Function.constVoid,
    }: {
        readonly node: HTMLElement;
        readonly space: () => CoordinateSpace;
        readonly latest: () => typeof Args.Type & { readonly pan?: boolean };
        readonly press: (down: PointerEvent, box: CoordinateSpace) => Press;
        readonly canPinch?: () => boolean;
        readonly isActive?: () => boolean;
        readonly onHalt?: () => void;
    }) {
        const signal = yield* Effect.abortSignal;
        const page = node.ownerDocument;
        const contextWindow = page.defaultView ?? globalThis.window;
        const activePress = MutableRef.make<{ readonly session: PanSession; readonly pointerId: number; readonly onCancel: Press['onCancel']; readonly recordMove: (move: PointerEvent) => void; readonly restampHistory: (up: PointerEvent) => void } | undefined>(undefined);
        const draggedPointerId = MutableRef.make<number | undefined>(undefined);
        const end = () => {
            const hasMoved = node.matches('[data-dragging]');
            const previousPress = MutableRef.getAndSet(activePress, undefined);
            node.toggleAttribute('data-dragging', false);
            previousPress?.session.end();
            return () => previousPress?.onCancel(hasMoved);
        };
        const cancel = () => end()();
        const halt = () => {
            cancel();
            onHalt();
        };
        const start = (down: PointerEvent) => {
            const { axis, threshold = 3 } = latest();
            const box = space();
            const { onStart, onMove, onRelease, onCancel } = press(down, box);
            const lockedAxis = MutableRef.make(axis);
            const project = ({ x, y }: typeof Point.Type) => {
                const lock = MutableRef.get(lockedAxis);
                return { x: lock === 'y' ? 0 : x, y: lock === 'x' ? 0 : y };
            };
            const localPan = (pan: PanInfo) => {
                const transform = box.fromClient();
                const vector = (point: typeof Point.Type) => project(transform.transformPoint({ ...point, w: 0 }));
                return { ...pan, offset: vector(pan.offset), velocity: vector(pan.velocity) };
            };
            const moves = MutableRef.make(Chunk.empty<PanSession['history'][number]>());
            const releasedLength = MutableRef.make(Infinity);
            const recordMove = ({ clientX, clientY, timeStamp }: PointerEvent) => {
                MutableRef.update(moves, Chunk.append({ x: clientX, y: clientY, timestamp: timeStamp }));
            };
            const restampHistory = ({ pageX, pageY, clientX, clientY, timeStamp }: PointerEvent) => {
                const pagePoints = Chunk.toReadonlyArray(MutableRef.get(moves)).map(({ x, y, timestamp }) => ({ x: x + pageX - clientX, y: y + pageY - clientY, timestamp }));
                session.history = session.history.slice(0, 1).flatMap((origin) => [{ ...origin, timestamp: down.timeStamp }, ...Array.dropWhile(pagePoints, (point) => distance2D(point, origin) < threshold), { x: pageX, y: pageY, timestamp: timeStamp }]);
                MutableRef.set(releasedLength, session.history.length);
            };
            const session = new PanSession(
                down,
                {
                    onStart: (_, { offset }) => {
                        const { x, y } = toLocal(box, { ...offset, w: 0 });
                        const share = Math.min(1, threshold / (Math.hypot(offset.x, offset.y) || 1));
                        const dominant = Math.abs(x) >= Math.abs(y) ? 'x' : 'y';
                        MutableRef.set(lockedAxis, axis === 'dominant' ? dominant : axis);
                        MutableRef.set(draggedPointerId, down.pointerId);
                        node.toggleAttribute('data-dragging', true);
                        Result.try(() => node.setPointerCapture(down.pointerId));
                        onStart?.(Record.map(project({ x, y }), (value) => value * share));
                    },
                    onMove: (_, pan) => {
                        session.history.splice(MutableRef.get(releasedLength));
                        onMove(localPan(pan));
                    },
                    onEnd: ({ type }, pan) => {
                        const lastPan = localPan(pan);
                        const cancelPress = end();
                        const finish = type === 'pointercancel' ? cancelPress : () => onRelease(lastPan);
                        finish();
                    },
                    resumeAnimation: cancel,
                },
                { element: node, contextWindow, distanceThreshold: threshold },
            );
            MutableRef.set(activePress, { session, pointerId: down.pointerId, onCancel, recordMove, restampHistory });
        };
        const touchActions = new Map<HTMLElement, { readonly originalAction: string; readonly appliedAction: string }>();
        const guard = () => {
            const { axis, handle, pointerTypes = Pointer.literals, pan = true, disabled = false } = latest();
            const grips = handle === undefined ? [node] : [...node.querySelectorAll<HTMLElement>(handle)];
            const gestureAction = [...(axis === 'y' ? ['pan-x'] : []), ...(axis === 'x' ? ['pan-y'] : []), ...(canPinch() ? [] : ['pinch-zoom'])].join(' ') || 'none';
            grips.forEach((grip) => {
                const { touchAction } = grip.style;
                const { originalAction: savedAction = touchAction, appliedAction } = touchActions.get(grip) ?? {};
                const originalAction = touchAction === appliedAction ? savedAction : touchAction;
                const idleAction = originalAction === '' && canPinch() ? 'pan-x pan-y' : originalAction;
                const panAction = pan && pointerTypes.includes('touch') ? gestureAction : idleAction;
                const nextAction = disabled ? originalAction : panAction;
                grip.style.setProperty('touch-action', nextAction);
                touchActions.set(grip, { originalAction, appliedAction: grip.style.touchAction });
            });
        };
        const refuse = (event: globalThis.Event) => consume(event, MutableRef.get(activePress) !== undefined);
        const captureOptions = { signal, capture: true };
        const pressOf = ({ pointerId }: PointerEvent) => {
            const current = MutableRef.get(activePress);
            return current?.pointerId === pointerId ? current : undefined;
        };
        contextWindow.addEventListener('pointermove', (move) => pressOf(move)?.recordMove(move), captureOptions);
        contextWindow.addEventListener('pointerup', (up) => pressOf(up)?.restampHistory(up), captureOptions);
        page.addEventListener('dragstart', refuse, captureOptions);
        page.addEventListener('selectstart', refuse, captureOptions);
        page.addEventListener(
            'click',
            (event) => {
                const pointerId = MutableRef.get(draggedPointerId);
                consume(event, pointerId !== undefined && event.detail > 0 && (!('pointerId' in event) || event.pointerId === pointerId));
            },
            captureOptions,
        );
        page.addEventListener('visibilitychange', halt, captureOptions);
        contextWindow.addEventListener('blur', halt, { signal });
        page.addEventListener(
            'pointerdown',
            () => {
                MutableRef.set(draggedPointerId, undefined);
            },
            captureOptions,
        );
        node.addEventListener(
            'pointerdown',
            (down) => {
                if (down.isPrimary && latest().pan !== false && canStart(node, down, latest())) {
                    cancel();
                    start(down);
                }
            },
            { signal },
        );
        page.addEventListener(
            'keydown',
            (event) => {
                const isOwn = event.key === 'Escape' && isActive();
                consume(event, isOwn);
                if (isOwn) {
                    halt();
                }
            },
            captureOptions,
        );
        yield* Effect.addFinalizer(() =>
            Effect.sync(() => {
                cancel();
                touchActions.forEach(({ originalAction, appliedAction }, grip) => {
                    grip.style.setProperty('touch-action', grip.style.touchAction === appliedAction ? originalAction : grip.style.touchAction);
                });
            }),
        );
        yield* Renderer.onFlush({ after: guard });
        return {
            cancel,
            isPressed: () => MutableRef.get(activePress) !== undefined,
            follow: (): void => {
                guard();
                if (latest().disabled === true) {
                    halt();
                }
            },
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pan };
