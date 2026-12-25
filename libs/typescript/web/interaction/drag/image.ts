import { Array, Effect, FiberMap, Function, MutableRef, Option } from 'effect';
import { Renderer } from 'effect/ui';
import { HtmlSubscription } from 'effect/ui/html';
import { atRest } from '#/at-rest';
import { CoordinateSpace } from '#/coordinate-space';

// --- [VALUES] --------------------------------------------------------------------------

const prefix = 'data-drag-';

const image = `${prefix}image`;

const preview = `${prefix}preview`;

const afloat = { position: 'fixed', inset: '0 auto auto 0', margin: '0', border: '0', padding: '0', width: 'max-content', height: 'max-content', overflow: 'visible', background: 'none', color: 'inherit', pointerEvents: 'none', transformOrigin: '0 0' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Point {
    readonly x: number;
    readonly y: number;
}

interface Flight {
    readonly host: HTMLElement;
    readonly copy: HTMLElement;
    readonly row: Element;
    readonly order: number;
    readonly start: Point;
    readonly at: Point;
    readonly corner: Point;
    readonly unit: number;
    readonly place?: () => Option.Option<Element | undefined>;
    readonly cover?: Animation | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const finite = (root: Element, options?: GetAnimationsOptions): readonly Animation[] => root.getAnimations(options).filter(({ effect }) => Number.isFinite(effect?.getComputedTiming().endTime));

// --- [COPY]

const pairs = (source: Element, copy: Element) => Array.zip([source, ...source.querySelectorAll('*')], [copy, ...copy.querySelectorAll('*')]);

const only = <Kind extends Element>(parts: ReturnType<typeof pairs>, kind: abstract new () => Kind) => parts.flatMap(([from, to]) => (from instanceof kind ? [[from, to] as const] : []));

const pictureOf = (drawn: HTMLCanvasElement | HTMLVideoElement): HTMLCanvasElement => {
    const [width, height] = drawn instanceof HTMLVideoElement ? [drawn.videoWidth, drawn.videoHeight] : [drawn.width, drawn.height];
    const picture = Object.assign(drawn.ownerDocument.createElement('canvas'), { className: drawn.className, width, height });
    picture.style.cssText = drawn.style.cssText;
    (width * height > 0 ? picture.getContext('2d') : null)?.drawImage(drawn, 0, 0);
    return picture;
};

const copyOf = (source: HTMLElement): HTMLElement => {
    const copy = source.ownerDocument.importNode(source, true);
    const { width, height, display } = getComputedStyle(source);
    const parts = pairs(source, copy);
    parts.forEach(([from, to]) =>
        to
            .getAttributeNames()
            .filter((name) => name === 'id' || name === 'name' || name.startsWith(prefix) || (from instanceof HTMLIFrameElement && name.startsWith('src')))
            .forEach((name) => {
                to.removeAttribute(name);
            }),
    );
    only(parts, HTMLOptionElement).forEach(([{ selected }, option]) => {
        Object.assign(option, { selected });
    });
    only(parts, HTMLTableCellElement)
        .filter(([cell]) => display === 'table-row' && cell.parentElement === source)
        .forEach(([cell, drawn]) => {
            drawn.setAttribute('style', `${cell.style.cssText}; width: ${getComputedStyle(cell).width}`);
        });
    Object.assign(copy.style, { width, height, margin: '0' });
    [...only(parts, HTMLCanvasElement), ...only(parts, HTMLVideoElement)].forEach(([drawn, blank]) => {
        blank.replaceWith(pictureOf(drawn));
    });
    return Object.assign(copy, { hidden: false });
};

const lift = (row: HTMLElement, order: number, drawn: DOMRect, start: Point): Flight => {
    const { ownerDocument, parentElement } = row;
    const root = row.getRootNode();
    const above = parentElement ?? (root instanceof ShadowRoot ? root.host : null);
    const around = above instanceof HTMLElement ? above : ownerDocument.body;
    const source = row.querySelector<HTMLElement>(`[${preview}]`) ?? row;
    const copy = copyOf(source);
    const host = Object.assign(ownerDocument.createElement('div'), { popover: 'manual', inert: true, ariaHidden: 'true' });
    const { gridTemplateColumns, columnGap } = getComputedStyle(around);
    host.setAttribute(image, 'held');
    Object.assign(host.style, afloat, getComputedStyle(source).gridTemplateColumns.startsWith('subgrid') && { display: 'grid', gridTemplateColumns, columnGap });
    host.append(copy);
    row.parentNode?.append(host);
    host.showPopover();
    pairs(source, copy)
        .filter(([{ scrollLeft, scrollTop }]) => scrollLeft !== 0 || scrollTop !== 0)
        .forEach(([{ scrollLeft, scrollTop }, to]) => {
            to.scrollTo({ left: scrollLeft, top: scrollTop, behavior: 'instant' });
        });
    finite(host, { subtree: true }).forEach((animation) => {
        animation.finish();
    });
    const { a: unit } = new CoordinateSpace(host).fromClient();
    const { a, b, c, d } = new CoordinateSpace(around).fromClient().inverse().scale(unit);
    Object.assign(host.style, { transform: `matrix(${[a, b, c, d, 0, 0].join(', ')})` });
    const shown = copy.getBoundingClientRect();
    const corner = { x: start.x - ((start.x - drawn.x) / drawn.width) * shown.width, y: start.y - ((start.y - drawn.y) / drawn.height) * shown.height };
    Object.assign(host.style, { left: `${(corner.x - shown.x) * unit}px`, top: `${(corner.y - shown.y) * unit}px` });
    return { host, copy, row, order, start, at: start, corner, unit };
};

const shift = ({ host, start, unit }: Flight, to: Point): void => {
    Object.assign(host.style, { translate: `${(to.x - start.x) * unit}px ${(to.y - start.y) * unit}px` });
};

// --- [FLIGHT]

const make = Effect.fnUntraced(function* (node: Element) {
    const { listen } = yield* HtmlSubscription.AnimationFrames;
    const signal = yield* Effect.abortSignal;
    const watch = yield* FiberMap.makeRuntime<never, HTMLElement>();
    const flights = MutableRef.make<readonly Flight[]>([]);
    const drop = (ends: (flight: Flight) => boolean): void => {
        const ended = MutableRef.get(flights).filter(ends);
        MutableRef.update(flights, (held) => held.filter((flight) => !ended.includes(flight)));
        ended.forEach(({ host, cover }) => {
            host.remove();
            cover?.cancel();
        });
    };
    const arrival = (host: HTMLElement) =>
        Effect.suspend(() => {
            const travels = finite(host);
            return Effect.as(
                Effect.all(
                    travels.map(({ finished }) => Effect.tryPromise({ try: () => finished, catch: Function.constVoid })),
                    { mode: 'result', concurrency: 'unbounded' },
                ),
                travels.length,
            );
        }).pipe(Effect.repeat({ until: (travels) => travels === 0 }), Effect.andThen(Effect.sync(() => drop((flight) => flight.host === host && Option.isSome(flight.place?.() ?? Option.none())))));
    const approach = (flight: Flight): Flight =>
        Option.match(flight.place?.() ?? Option.none(), {
            onNone: () => {
                const { host, at, cover } = flight;
                host.setAttribute(image, host.getAttribute(image) === 'held' ? 'held' : 'travelling');
                shift(flight, at);
                cover?.cancel();
                return { ...flight, cover: undefined };
            },
            onSome: (target) => {
                const { host, start, corner } = flight;
                const box = target && atRest(node, () => target.getBoundingClientRect());
                host.setAttribute(image, box === undefined ? 'leaving' : 'travelling');
                (box === undefined ? [] : [{ x: start.x + box.x - corner.x, y: start.y + box.y - corner.y }]).forEach((to) => shift(flight, to));
                flight.cover?.cancel();
                watch(host, arrival(host), { onlyIfMissing: true });
                return { ...flight, row: target ?? flight.row, cover: target?.animate({ opacity: 0 }, { fill: 'forwards' }) };
            },
        });
    const waiting = MutableRef.make<(() => void) | undefined>(undefined);
    const settle = (): void => {
        MutableRef.getAndSet(waiting, undefined)?.();
        MutableRef.update(flights, Array.map(approach));
    };
    const settleSoon = (): void => {
        MutableRef.update(waiting, (stop) => stop ?? (MutableRef.get(flights).some(({ place }) => place !== undefined) ? listen(settle) : undefined));
    };
    [node.getRootNode(), node.ownerDocument].forEach((root) => {
        root.addEventListener('scroll', settleSoon, { capture: true, passive: true, signal });
    });
    yield* Renderer.onFlush({
        after: () => {
            const lost = MutableRef.get(flights).filter(({ host }) => !host.isConnected);
            lost.forEach(({ host }) => {
                node.append(host);
                host.showPopover();
            });
            settleSoon();
        },
    });
    yield* Effect.addFinalizer(() =>
        Effect.sync(() => {
            drop(() => true);
            settle();
        }),
    );
    return {
        lift: (rows: readonly HTMLElement[], start: Point): void => {
            const [held] = rows;
            const flying = new Map(MutableRef.get(flights).map(({ row, copy }) => [row, copy]));
            const drawn = (held?.querySelector(`[${preview}]`) instanceof HTMLElement ? [held] : rows).map((row, order) => ({ row, order, box: (flying.get(row) ?? row).getBoundingClientRect() })).filter(({ box }) => box.width > 0 && box.height > 0);
            const lifted = drawn.map(({ row, order, box }) => lift(row, order, box, start));
            drop(({ row }) => rows.some((other) => other === row));
            MutableRef.update(flights, Array.appendAll(lifted));
        },
        follow: (point: Point, by: 'pointer' | 'keyboard'): void => {
            MutableRef.update(flights, Array.map((flight) => (flight.place === undefined ? { ...flight, at: point } : flight)));
            MutableRef.get(flights)
                .filter(({ place }) => place === undefined)
                .forEach((flight) => {
                    flight.host.setAttribute(image, by === 'pointer' ? 'held' : 'travelling');
                    shift(flight, point);
                });
        },
        land: (places: () => Option.Option<readonly (Element | undefined)[]>): void => {
            MutableRef.update(
                flights,
                Array.map((flight) => (flight.place === undefined ? { ...flight, place: () => Option.map(places(), (found) => found[flight.order]) } : flight)),
            );
            settleSoon();
        },
    };
});

const DragImage = { image, preview, make } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DragImage };
