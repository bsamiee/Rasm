import { Effect, MutableRef, Number, Queue, Record, Stream } from 'effect';
import { HtmlSubscription } from 'effect/ui/html';
import { ancestors } from '#/ancestors';
import type { Point } from '#/point';

// --- [VALUES] --------------------------------------------------------------------------

const type = 'coordinatespace';

const layoutStep = 1 / 60;

const stretch = 2 ** 14;

// --- [TYPES] ---------------------------------------------------------------------------

interface Reading {
    readonly transforms: string;
    readonly measuredRect: DOMRect;
    readonly linear: DOMMatrixReadOnly;
    readonly map: DOMMatrixReadOnly;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const transformsOf = ({ transform, rotate, scale, zoom, offset }: CSSStyleDeclaration): string => {
    const { a, b, c, d } = new DOMMatrixReadOnly(transform);
    return [a, b, c, d, rotate, scale, zoom, offset].join(' ');
};

const offsetAt = (node: Element, clientX: number, clientY: number): DOMPointReadOnly => {
    const { PointerEvent } = node.ownerDocument.defaultView ?? globalThis;
    const event = new PointerEvent(type, { clientX, clientY });
    const offset = new DOMPoint();
    node.addEventListener(
        type,
        () => {
            Object.assign(offset, { x: event.offsetX, y: event.offsetY });
        },
        { once: true },
    );
    node.dispatchEvent(event);
    return offset;
};

const linearOf = (node: Element, zoom: number): DOMMatrixReadOnly => {
    const origin = offsetAt(node, 0, 0);
    const right = offsetAt(node, stretch, 0);
    const down = offsetAt(node, 0, stretch);
    return new DOMMatrixReadOnly([right.x - origin.x, right.y - origin.y, down.x - origin.x, down.y - origin.y, 0, 0]).scale(1 / (stretch * zoom));
};

const middleOf = (node: HTMLElement): DOMPointReadOnly => {
    const { borderLeftWidth, borderRightWidth, borderTopWidth, direction } = getComputedStyle(node);
    const { left, right, top } = Record.map({ left: borderLeftWidth, right: borderRightWidth, top: borderTopWidth }, (width) => globalThis.Number.parseFloat(width));
    const rtlScrollbar = direction === 'rtl' ? Math.round(node.offsetWidth - node.clientWidth - left - right) : 0;
    const scrollbar = Number.max(Math.ceil(node.clientLeft - left - 1 / 2), 0) || rtlScrollbar;
    return new DOMPointReadOnly(node.offsetWidth / 2 - left - scrollbar, node.offsetHeight / 2 - top);
};

const read = (node: HTMLElement, last?: Reading): Reading => {
    const rect = node.getBoundingClientRect();
    const styles = ancestors(node).map((element) => getComputedStyle(element));
    const transforms = styles.map(transformsOf).join();
    const isSameShape = last?.transforms === transforms && Math.hypot(rect.width - last.measuredRect.width, rect.height - last.measuredRect.height) < layoutStep;
    const { measuredRect, linear } = isSameShape ? last : { measuredRect: rect, linear: linearOf(node, Number.multiplyAll(styles.map(({ zoom }) => globalThis.Number.parseFloat(zoom)))) };
    const { x, y } = middleOf(node);
    const map = new DOMMatrixReadOnly()
        .translate(x, y)
        .multiply(linear)
        .translate((rect.left + rect.right) / -2, (rect.top + rect.bottom) / -2);
    return isSameShape && map.e === last.map.e && map.f === last.map.f ? last : { transforms, measuredRect, linear, map };
};

const frames = Stream.callback<number>(
    (queue) =>
        HtmlSubscription.AnimationFrames.use(({ listen }) =>
            Effect.acquireRelease(
                Effect.sync(() =>
                    listen((time) => {
                        Queue.offerUnsafe(queue, time);
                    }),
                ),
                (stop) => Effect.sync(stop),
            ),
        ),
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
            Stream.prepend([undefined]),
            Stream.map(() => this.fromClient()),
            Stream.changesWith((one, other) => one === other),
        );
    }

    static bounds(rect: DOMRectInit, transform: DOMMatrixReadOnly): DOMRect {
        const { p1, p2, p3, p4 } = DOMQuad.fromRect(rect);
        return new DOMQuad(transform.transformPoint(p1), transform.transformPoint(p2), transform.transformPoint(p3), transform.transformPoint(p4)).getBounds();
    }

    toLocal(point: DOMPointInit): Point {
        const { x, y } = this.fromClient().transformPoint(point);
        return { x, y };
    }

    fromClient(): DOMMatrixReadOnly {
        return MutableRef.updateAndGet(this.#reading, (last) => read(this.#node, last)).map;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoordinateSpace };
