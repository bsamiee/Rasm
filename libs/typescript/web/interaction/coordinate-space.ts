import { Array, Effect, MutableRef, Number, Option, Queue, Record, Stream } from 'effect';
import { HtmlSubscription } from 'effect/ui/html';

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

const stylesAround = (node: Element): readonly CSSStyleDeclaration[] =>
    Array.unfold(
        Option.some(node),
        Option.map((element) => {
            const root = element.getRootNode();
            return [getComputedStyle(element), Option.fromNullOr(element.assignedSlot ?? element.parentElement ?? (root instanceof ShadowRoot ? root.host : null))] as const;
        }),
    );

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
    const styles = stylesAround(node);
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
        this.changes = Stream.suspend(() =>
            Stream.prepend(
                Stream.map(frames, () => this.fromClient()),
                [this.fromClient()],
            ),
        ).pipe(Stream.changesWith((one, other) => one === other));
    }

    fromClient(): DOMMatrixReadOnly {
        return MutableRef.updateAndGet(this.#reading, (last) => read(this.#node, last)).map;
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CoordinateSpace };
