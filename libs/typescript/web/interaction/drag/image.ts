import { Array, Effect, FiberMap, Function, MutableRef, Option } from 'effect';
import { Renderer } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { CoordinateSpace } from '#/coordinate-space';
import { readFinalLayout } from '#/final-layout';

// --- [VALUES] --------------------------------------------------------------------------

const prefix = 'data-drag-';

const image = `${prefix}image`;

const preview = `${prefix}preview`;

const popoverStyle = { position: 'fixed', inset: '0 auto auto 0', margin: '0', border: '0', padding: '0', width: 'max-content', height: 'max-content', overflow: 'visible', background: 'none', color: 'inherit', pointerEvents: 'none', transformOrigin: '0 0' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Picture {
    readonly host: HTMLElement;
    readonly copy: HTMLElement;
    readonly row: Element;
    readonly index: number;
    readonly origin: Point;
    readonly position: Point;
    readonly corner: Point;
    readonly zoom: number;
    readonly getTarget?: () => Option.Option<Element | undefined>;
    readonly hiding?: Animation | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findFiniteAnimations = (root: Element, options?: GetAnimationsOptions): readonly Animation[] => root.getAnimations(options).filter(({ effect }) => Number.isFinite(effect?.getComputedTiming().endTime));

// --- [COPY]

const pairElements = (source: Element, copy: Element) => Array.zip([source, ...source.querySelectorAll('*')], [copy, ...copy.querySelectorAll('*')]);

const filterPairs = <Kind extends Element>(elementPairs: ReturnType<typeof pairElements>, kind: abstract new () => Kind) => elementPairs.flatMap(([from, to]) => (from instanceof kind ? [[from, to] as const] : []));

const toCanvas = (original: HTMLCanvasElement | HTMLVideoElement): HTMLCanvasElement => {
    const [width, height] = original instanceof HTMLVideoElement ? [original.videoWidth, original.videoHeight] : [original.width, original.height];
    const canvas = Object.assign(original.ownerDocument.createElement('canvas'), { className: original.className, width, height });
    canvas.style.cssText = original.style.cssText;
    (width * height > 0 ? canvas.getContext('2d') : null)?.drawImage(original, 0, 0);
    return canvas;
};

const cloneSource = (source: HTMLElement): HTMLElement => {
    const copy = source.ownerDocument.importNode(source, true);
    const { width, height, display } = getComputedStyle(source);
    const elementPairs = pairElements(source, copy);
    elementPairs.forEach(([from, to]) =>
        to
            .getAttributeNames()
            .filter((name) => name === 'id' || name === 'name' || name.startsWith(prefix) || (from instanceof HTMLIFrameElement && name.startsWith('src')))
            .forEach((name) => {
                to.removeAttribute(name);
            }),
    );
    filterPairs(elementPairs, HTMLOptionElement).forEach(([{ selected }, option]) => {
        Object.assign(option, { selected });
    });
    filterPairs(elementPairs, HTMLTableCellElement)
        .filter(([cell]) => display === 'table-row' && cell.parentElement === source)
        .forEach(([cell, clonedCell]) => {
            clonedCell.setAttribute('style', `${cell.style.cssText}; width: ${getComputedStyle(cell).width}`);
        });
    Object.assign(copy.style, { width, height, margin: '0' });
    [...filterPairs(elementPairs, HTMLCanvasElement), ...filterPairs(elementPairs, HTMLVideoElement)].forEach(([original, blank]) => {
        blank.replaceWith(toCanvas(original));
    });
    return Object.assign(copy, { hidden: false });
};

const lift = (row: HTMLElement, index: number, box: DOMRect, origin: Point): Picture => {
    const { ownerDocument, parentElement } = row;
    const root = row.getRootNode();
    const parent = parentElement ?? (root instanceof ShadowRoot ? root.host : null);
    const container = parent instanceof HTMLElement ? parent : ownerDocument.body;
    const source = row.querySelector<HTMLElement>(`[${preview}]`) ?? row;
    const copy = cloneSource(source);
    const host = Object.assign(ownerDocument.createElement('div'), { popover: 'manual', inert: true, ariaHidden: 'true' });
    const { gridTemplateColumns, columnGap } = getComputedStyle(container);
    host.setAttribute(image, 'dragging');
    Object.assign(host.style, popoverStyle, getComputedStyle(source).gridTemplateColumns.startsWith('subgrid') && { display: 'grid', gridTemplateColumns, columnGap });
    host.append(copy);
    row.parentNode?.append(host);
    host.showPopover();
    pairElements(source, copy)
        .filter(([{ scrollLeft, scrollTop }]) => scrollLeft !== 0 || scrollTop !== 0)
        .forEach(([{ scrollLeft, scrollTop }, to]) => {
            to.scrollTo({ left: scrollLeft, top: scrollTop, behavior: 'instant' });
        });
    findFiniteAnimations(host, { subtree: true }).forEach((animation) => {
        animation.finish();
    });
    const { a: zoom } = new CoordinateSpace(host).fromClient();
    const { a, b, c, d } = new CoordinateSpace(container).fromClient().inverse().scale(zoom);
    Object.assign(host.style, { transform: `matrix(${[a, b, c, d, 0, 0].join(', ')})` });
    const copyBox = copy.getBoundingClientRect();
    const corner = { x: origin.x - ((origin.x - box.x) / box.width) * copyBox.width, y: origin.y - ((origin.y - box.y) / box.height) * copyBox.height };
    Object.assign(host.style, { left: `${(corner.x - copyBox.x) * zoom}px`, top: `${(corner.y - copyBox.y) * zoom}px` });
    return { host, copy, row, index, origin, position: origin, corner, zoom };
};

const translate = ({ host, origin, zoom }: Picture, to: Point): void => {
    Object.assign(host.style, { translate: `${(to.x - origin.x) * zoom}px ${(to.y - origin.y) * zoom}px` });
};

// --- [LANDING]

const make = Effect.fnUntraced(function* (node: Element) {
    const { listen } = yield* HtmlSubscription.AnimationFrames;
    const signal = yield* Effect.abortSignal;
    const fork = yield* FiberMap.makeRuntime<never, HTMLElement>();
    const pictures = MutableRef.make<readonly Picture[]>([]);
    const remove = (isEnded: (picture: Picture) => boolean): void => {
        const removed = MutableRef.get(pictures).filter(isEnded);
        MutableRef.update(pictures, (current) => current.filter((picture) => !removed.includes(picture)));
        removed.forEach(({ host, hiding }) => {
            host.remove();
            hiding?.cancel();
        });
    };
    const waitForTransitions = (host: HTMLElement) =>
        Effect.suspend(() => {
            const transitions = findFiniteAnimations(host);
            return Effect.as(
                Effect.all(
                    transitions.map(({ finished }) => Effect.tryPromise({ try: () => finished, catch: Function.constVoid })),
                    { mode: 'result', concurrency: 'unbounded' },
                ),
                transitions.length,
            );
        }).pipe(Effect.repeat({ until: (transitions) => transitions === 0 }), Effect.andThen(Effect.sync(() => remove((picture) => picture.host === host && Option.isSome(picture.getTarget?.() ?? Option.none())))));
    const moveToTarget = (picture: Picture): Picture =>
        Option.match(picture.getTarget?.() ?? Option.none(), {
            onNone: () => {
                const { host, position, hiding } = picture;
                host.setAttribute(image, host.getAttribute(image) === 'dragging' ? 'dragging' : 'moving');
                translate(picture, position);
                hiding?.cancel();
                return { ...picture, hiding: undefined };
            },
            onSome: (target) => {
                const { host, origin, corner } = picture;
                const box = target && readFinalLayout(node, () => target.getBoundingClientRect());
                host.setAttribute(image, box === undefined ? 'leaving' : 'moving');
                (box === undefined ? [] : [{ x: origin.x + box.x - corner.x, y: origin.y + box.y - corner.y }]).forEach((to) => translate(picture, to));
                picture.hiding?.cancel();
                fork(host, waitForTransitions(host), { onlyIfMissing: true });
                return { ...picture, row: target ?? picture.row, hiding: target?.animate({ opacity: 0 }, { fill: 'forwards' }) };
            },
        });
    const cancelFrameRef = MutableRef.make<(() => void) | undefined>(undefined);
    const update = (): void => {
        MutableRef.getAndSet(cancelFrameRef, undefined)?.();
        MutableRef.update(pictures, Array.map(moveToTarget));
    };
    const scheduleUpdate = (): void => {
        MutableRef.update(cancelFrameRef, (cancelFrame) => cancelFrame ?? (MutableRef.get(pictures).some(({ getTarget }) => getTarget !== undefined) ? listen(update) : undefined));
    };
    [node.getRootNode(), node.ownerDocument].forEach((root) => {
        root.addEventListener('scroll', scheduleUpdate, { capture: true, passive: true, signal });
    });
    yield* Renderer.onFlush({
        after: () => {
            const detached = MutableRef.get(pictures).filter(({ host }) => !host.isConnected);
            detached.forEach(({ host }) => {
                node.append(host);
                host.showPopover();
            });
            scheduleUpdate();
        },
    });
    yield* Effect.addFinalizer(() =>
        Effect.sync(() => {
            remove(() => true);
            update();
        }),
    );
    return {
        lift: (rows: readonly HTMLElement[], origin: Point): void => {
            const [dragged] = rows;
            const copies = new Map(MutableRef.get(pictures).map(({ row, copy }) => [row, copy]));
            const visible = (dragged?.querySelector(`[${preview}]`) instanceof HTMLElement ? [dragged] : rows).map((row, index) => ({ row, index, box: (copies.get(row) ?? row).getBoundingClientRect() })).filter(({ box }) => box.width > 0 && box.height > 0);
            const added = visible.map(({ row, index, box }) => lift(row, index, box, origin));
            remove(({ row }) => rows.some((other) => other === row));
            MutableRef.update(pictures, Array.appendAll(added));
        },
        follow: (point: Point, by: 'pointer' | 'keyboard'): void => {
            MutableRef.update(
                pictures,
                Array.map((picture) => (picture.getTarget === undefined ? { ...picture, position: point } : picture)),
            );
            MutableRef.get(pictures)
                .filter(({ getTarget }) => getTarget === undefined)
                .forEach((picture) => {
                    picture.host.setAttribute(image, by === 'pointer' ? 'dragging' : 'moving');
                    translate(picture, point);
                });
        },
        land: (getTargets: () => Option.Option<readonly (Element | undefined)[]>): void => {
            MutableRef.update(
                pictures,
                Array.map((picture) => (picture.getTarget === undefined ? { ...picture, getTarget: () => Option.map(getTargets(), (targets) => targets[picture.index]) } : picture)),
            );
            scheduleUpdate();
        },
    };
});

const DragImage = { image, preview, make } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragImage };
