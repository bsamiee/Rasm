import { Effect, MutableRef, Number, Queue, Record, Stream } from 'effect';
import { HtmlSubscription } from 'effect/ui/html';

// --- [VALUES] --------------------------------------------------------------------------

const type = 'coordinatespace';

const layoutStep = 1 / 64;

// --- [TYPES] ---------------------------------------------------------------------------

interface Reading {
    readonly probed: DOMRect;
    readonly shape: DOMMatrixReadOnly;
    readonly rect: DOMRect;
    readonly map: DOMMatrixReadOnly;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const zoomOf = (node: Element): number => {
    const root = node.getRootNode();
    const above = node.assignedSlot ?? node.parentElement ?? (root instanceof ShadowRoot ? root.host : null);
    return globalThis.Number.parseFloat(getComputedStyle(node).zoom) * (above === null ? 1 : zoomOf(above));
};

const offsetAt = (node: HTMLElement, clientX: number, clientY: number): { readonly x: number; readonly y: number } => {
    const event = new PointerEvent(type, { clientX, clientY });
    const offset = MutableRef.make({ x: 0, y: 0 });
    node.addEventListener(
        type,
        () => {
            MutableRef.set(offset, { x: event.offsetX, y: event.offsetY });
        },
        { once: true },
    );
    node.dispatchEvent(event);
    return MutableRef.get(offset);
};

const shapeOf = (node: HTMLElement): DOMMatrixReadOnly => {
    const { innerWidth, innerHeight } = node.ownerDocument.defaultView ?? globalThis;
    const style = getComputedStyle(node);
    const border = Record.map({ left: style.borderLeftWidth, right: style.borderRightWidth, top: style.borderTopWidth }, (width) => globalThis.Number.parseFloat(width));
    const scrollbar = style.direction === 'rtl' ? Math.round(node.offsetWidth - node.clientWidth - border.left - border.right) : 0;
    const zoom = zoomOf(node);
    const origin = offsetAt(node, 0, 0);
    const right = offsetAt(node, innerWidth, 0);
    const down = offsetAt(node, 0, innerHeight);
    return new DOMMatrixReadOnly([(right.x - origin.x) / innerWidth / zoom, (right.y - origin.y) / innerWidth / zoom, (down.x - origin.x) / innerHeight / zoom, (down.y - origin.y) / innerHeight / zoom, node.offsetWidth / 2 - border.left - scrollbar, node.offsetHeight / 2 - border.top]);
};

const read = (node: HTMLElement, last?: Reading): Reading => {
    const rect = node.getBoundingClientRect();
    const isSameShape = last !== undefined && Number.max(Math.abs(rect.width - last.probed.width), Math.abs(rect.height - last.probed.height)) < layoutStep;
    const { probed, shape } = isSameShape ? last : { probed: rect, shape: shapeOf(node) };
    const isStill = isSameShape && rect.left === last.rect.left && rect.top === last.rect.top;
    return isStill ? last : { probed, shape, rect, map: shape.translate((rect.left + rect.right) / -2, (rect.top + rect.bottom) / -2) };
};

const frames = Stream.callback<number>(
    Effect.fnUntraced(function* (queue) {
        const { listen } = yield* HtmlSubscription.AnimationFrames;
        yield* Effect.acquireRelease(
            Effect.sync(() =>
                listen((time) => {
                    Queue.offerUnsafe(queue, time);
                }),
            ),
            (stop) => Effect.sync(stop),
        );
    }),
    { bufferSize: 1, strategy: 'sliding' },
);

class CoordinateSpace {
    readonly changes: Stream.Stream<DOMMatrixReadOnly>;

    readonly #node: HTMLElement;

    readonly #reading: MutableRef.MutableRef<Reading>;

    constructor(node: HTMLElement) {
        this.#node = node;
        this.#reading = MutableRef.make(read(node));
        this.changes = frames.pipe(
            Stream.map(() => this.fromClient()),
            Stream.changesWith((one, other) => one === other),
        );
    }

    fromClient(): DOMMatrixReadOnly {
        return MutableRef.updateAndGet(this.#reading, (last) => read(this.#node, last)).map;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoordinateSpace };
