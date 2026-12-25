import type { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Effect, Function, MutableRef, Record, Result, Schema } from 'effect';
import { Renderer } from 'effect/ui';
import { type PanInfo, PanSession, time } from 'motion-dom';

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
    readonly started?: (slack: typeof Point.Type) => void;
    readonly moved: (pan: PanInfo) => void;
    readonly released: (pan: PanInfo) => void;
    readonly cancelled: (hasMoved: boolean) => void;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const canStart = (node: HTMLElement, event: PointerEvent, { handle, ignore, pointerTypes = Pointer.literals, disabled = false }: typeof Args.Type) => {
    const path = event.composedPath();
    const inside = path.slice(0, path.indexOf(node) + 1).filter((element) => element instanceof Element);
    const on = (selector: string) => inside.some((element) => element.matches(selector));
    return !disabled && event.button === 0 && pointerTypes.some((pointerType) => pointerType === event.pointerType) && (handle === undefined || on(handle)) && (ignore === undefined || !on(ignore));
};

const take = (event: globalThis.Event, mine: boolean) => {
    const taken = mine ? event : undefined;
    taken?.preventDefault();
    taken?.stopImmediatePropagation();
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
        pinches = Function.constFalse,
        holds = () => node.matches('[data-dragging]'),
        dropped = Function.constVoid,
    }: {
        readonly node: HTMLElement;
        readonly space: () => CoordinateSpace;
        readonly latest: () => typeof Args.Type & { readonly pan?: boolean };
        readonly press: (down: PointerEvent, box: CoordinateSpace) => Press;
        readonly pinches?: () => boolean;
        readonly holds?: () => boolean;
        readonly dropped?: () => void;
    }) {
        const signal = yield* Effect.abortSignal;
        const page = node.ownerDocument;
        const contextWindow = page.defaultView ?? globalThis.window;
        const held = MutableRef.make<{ readonly session: PanSession; readonly cancelled: Press['cancelled'] } | undefined>(undefined);
        const dragged = MutableRef.make<number | undefined>(undefined);
        const end = () => {
            const hasMoved = node.matches('[data-dragging]');
            const ended = MutableRef.getAndSet(held, undefined);
            node.toggleAttribute('data-dragging', false);
            ended?.session.end();
            return () => ended?.cancelled(hasMoved);
        };
        const cancel = () => end()();
        const halt = () => {
            cancel();
            dropped();
        };
        const start = (down: PointerEvent) => {
            const { axis, threshold = 3 } = latest();
            const box = space();
            const { started, moved, released, cancelled } = press(down, box);
            const free = MutableRef.make(axis);
            const along = (point: typeof Point.Type) => Record.map(toLocal(box, { ...point, w: 0 }), (value, each) => ((MutableRef.get(free) ?? each) === each ? value : 0));
            contextWindow.addEventListener(
                'pointerup',
                ({ pageX, pageY }) => {
                    session.history.push({ x: pageX, y: pageY, timestamp: time.now() });
                },
                { signal, capture: true, once: true },
            );
            const session = new PanSession(
                down,
                {
                    onStart: (_, { offset }) => {
                        const { x, y } = toLocal(box, { ...offset, w: 0 });
                        const share = Math.min(1, threshold / (Math.hypot(offset.x, offset.y) || 1));
                        const dominant = Math.abs(x) >= Math.abs(y) ? 'x' : 'y';
                        MutableRef.set(free, axis === 'dominant' ? dominant : axis);
                        MutableRef.set(dragged, down.pointerId);
                        node.toggleAttribute('data-dragging', true);
                        Result.try(() => node.setPointerCapture(down.pointerId));
                        started?.(Record.map(along(offset), (value) => value * share));
                    },
                    onMove: (_, pan) => moved({ ...pan, offset: along(pan.offset), velocity: along(pan.velocity) }),
                    onEnd: ({ type }, pan) => {
                        const last = { ...pan, offset: along(pan.offset), velocity: along(pan.velocity) };
                        const drop = end();
                        const finish = type === 'pointercancel' ? drop : () => released(last);
                        finish();
                    },
                    resumeAnimation: cancel,
                },
                { element: node, contextWindow, distanceThreshold: threshold },
            );
            MutableRef.set(held, { session, cancelled });
        };
        const touchActions = new Map<HTMLElement, { readonly own: string; readonly written: string }>();
        const guard = () => {
            const { axis, handle, pointerTypes = Pointer.literals, pan = true, disabled = false } = latest();
            const grips = handle === undefined ? [node] : [...node.querySelectorAll<HTMLElement>(handle)];
            const free = [...(axis === 'y' ? ['pan-x'] : []), ...(axis === 'x' ? ['pan-y'] : []), ...(pinches() ? [] : ['pinch-zoom'])].join(' ') || 'none';
            grips.forEach((grip) => {
                const { touchAction } = grip.style;
                const { own = touchAction, written } = touchActions.get(grip) ?? {};
                const kept = touchAction === written ? own : touchAction;
                const left = kept === '' && pinches() ? 'pan-x pan-y' : kept;
                const panned = pan && pointerTypes.includes('touch') ? free : left;
                const taken = disabled ? kept : panned;
                grip.style.setProperty('touch-action', taken);
                touchActions.set(grip, { own: kept, written: grip.style.touchAction });
            });
        };
        const refuse = (event: globalThis.Event) => take(event, MutableRef.get(held) !== undefined);
        const always = { signal, capture: true };
        page.addEventListener('dragstart', refuse, always);
        page.addEventListener('selectstart', refuse, always);
        page.addEventListener(
            'click',
            (event) => {
                const pointerId = MutableRef.get(dragged);
                take(event, pointerId !== undefined && event.detail > 0 && (!('pointerId' in event) || event.pointerId === pointerId));
            },
            always,
        );
        page.addEventListener('visibilitychange', halt, always);
        contextWindow.addEventListener('blur', halt, { signal });
        page.addEventListener(
            'pointerdown',
            () => {
                MutableRef.set(dragged, undefined);
            },
            always,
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
                const mine = event.key === 'Escape' && holds();
                take(event, mine);
                if (mine) {
                    halt();
                }
            },
            always,
        );
        yield* Effect.addFinalizer(() =>
            Effect.sync(() => {
                cancel();
                touchActions.forEach(({ own, written }, grip) => {
                    grip.style.setProperty('touch-action', grip.style.touchAction === written ? own : grip.style.touchAction);
                });
            }),
        );
        yield* Renderer.onFlush({ after: guard });
        return {
            cancel,
            isHeld: () => MutableRef.get(held) !== undefined,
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
