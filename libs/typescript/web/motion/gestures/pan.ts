import type { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import type { Point } from '@rasm/web-interaction/point';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Array, Chunk, Effect, Function, MutableRef, Record, Result, Schema, Struct } from 'effect';
import { Renderer } from 'effect/ui';
import { distance2D, type PanInfo, PanSession } from 'motion-dom';

// --- [VALUES] --------------------------------------------------------------------------

const axes = { x: 'inline', y: 'block', dominant: 'dominant' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Press {
    readonly onStart?: (slack: Point) => void;
    readonly onMove: (pan: PanInfo) => void;
    readonly onRelease: (pan: PanInfo) => void;
    readonly onCancel: (hasMoved: boolean) => void;
}

const Pointer = Schema.Literals(['mouse', 'pen', 'touch']);

const Args = Schema.Struct({
    axis: Schema.optionalKey(Schema.Literals(Struct.keys(axes))),
    handle: Schema.optionalKey(Schema.String),
    ignore: Schema.optionalKey(Schema.String),
    pointerTypes: Pointer.pipe(Schema.Array, Schema.optionalKey),
    threshold: Schema.optionalKey(Schema.Finite),
    disabled: Schema.optionalKey(Schema.Boolean),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const canStart = (node: HTMLElement, event: PointerEvent, args: typeof Args.Type) => (args.pointerTypes ?? Pointer.literals).some((type) => type === event.pointerType) && Move.canStart(node, event, args);

const consume = (event: globalThis.Event, isOwn: boolean, act?: () => void) => {
    if (isOwn) {
        event.preventDefault();
        event.stopImmediatePropagation();
        act?.();
    }
};

const Pan = Object.assign(Args, {
    canStart,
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
        const end = (release?: () => void) => {
            const hasMoved = node.matches('[data-dragging]');
            const previousPress = MutableRef.getAndSet(activePress, undefined);
            node.toggleAttribute('data-dragging', false);
            previousPress?.session.end();
            (release ?? previousPress?.onCancel)?.(hasMoved);
        };
        const cancel = () => end();
        const halt = () => {
            cancel();
            onHalt();
        };
        const start = (down: PointerEvent) => {
            cancel();
            const { axis, threshold = 3 } = latest();
            const box = space();
            const { onStart, onMove, onRelease, onCancel } = press(down, box);
            const lockedAxis = MutableRef.make(axis);
            const project = ({ x, y }: Point) => {
                const lock = MutableRef.get(lockedAxis);
                return { x: lock === 'y' ? 0 : x, y: lock === 'x' ? 0 : y };
            };
            const localPan = (pan: PanInfo) => {
                const transform = box.fromClient();
                const vector = (point: Point) => project(transform.transformPoint({ ...point, w: 0 }));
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
                        const { x, y } = box.toLocal({ ...offset, w: 0 });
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
                        end(type === 'pointercancel' ? undefined : () => onRelease(lastPan));
                    },
                    resumeAnimation: cancel,
                },
                { element: node, contextWindow, distanceThreshold: threshold },
            );
            MutableRef.set(activePress, { session, pointerId: down.pointerId, onCancel, recordMove, restampHistory });
        };
        const restore = ({ originalAction, appliedAction }: { readonly originalAction: string; readonly appliedAction: string }, grip: HTMLElement) => {
            grip.style.setProperty('touch-action', grip.style.touchAction === appliedAction ? originalAction : grip.style.touchAction);
            touchActions.delete(grip);
        };
        const touchActions = new Map<HTMLElement, Parameters<typeof restore>[0]>();
        const guard = () => {
            const { axis, handle, pointerTypes = Pointer.literals, pan = true, disabled = false } = latest();
            const grips = new Set(handle === undefined ? [node] : node.querySelectorAll<HTMLElement>(handle));
            const pinch = canPinch();
            const gestureAction = Move.touchAction({ axis: axes[axis ?? 'dominant'], pinch: !pinch });
            touchActions
                .entries()
                .filter(([grip]) => !grips.has(grip))
                .forEach(([grip, action]) => restore(action, grip));
            grips.forEach((grip) => {
                const { touchAction } = grip.style;
                const { originalAction: savedAction = touchAction, appliedAction } = touchActions.get(grip) ?? {};
                const originalAction = touchAction === appliedAction ? savedAction : touchAction;
                const idleAction = originalAction === '' && pinch ? 'pan-x pan-y' : originalAction;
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
        const capture = <K extends keyof DocumentEventMap>(type: K, listener: (event: DocumentEventMap[K]) => void) => page.addEventListener(type, listener, captureOptions);
        capture('dragstart', refuse);
        capture('selectstart', refuse);
        capture('click', (event) => {
            const pointerId = MutableRef.get(draggedPointerId);
            consume(event, pointerId !== undefined && event.detail > 0 && (!('pointerId' in event) || event.pointerId === pointerId));
        });
        capture('visibilitychange', halt);
        capture('pointerdown', () => {
            MutableRef.set(draggedPointerId, undefined);
        });
        capture('keydown', (event) => consume(event, event.key === 'Escape' && isActive(), halt));
        contextWindow.addEventListener('blur', halt, { signal });
        node.addEventListener(
            'pointerdown',
            (down) => {
                const args = latest();
                (down.isPrimary && args.pan !== false && canStart(node, down, args) ? start : undefined)?.(down);
            },
            { signal },
        );
        yield* Effect.addFinalizer(() =>
            Effect.sync(() => {
                cancel();
                touchActions.forEach(restore);
            }),
        );
        yield* Renderer.onFlush({ after: guard });
        return {
            cancel,
            isPressed: () => MutableRef.get(activePress) !== undefined,
            follow: (): void => {
                guard();
                (latest().disabled === true ? halt : undefined)?.();
            },
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pan };
