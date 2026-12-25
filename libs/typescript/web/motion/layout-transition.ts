import { Array, Effect, Function, MutableRef, Order, Record, Schema } from 'effect';
import { Mount, Renderer } from 'effect/ui';
import { attach } from '#/attach';
import type { Pan } from '#/gestures/pan';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const PIN = 'layout-pin';

const RESIZE = 'layout-resize';

const SIZE = 'data-layout-size';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    transition: Schema.optionalKey(MotionToken),
    size: Schema.optionalKey(Schema.Literals(['instant', 'clip', 'surface'])),
    feather: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    selector: Schema.optionalKey(Schema.String),
    when: Schema.optionalKey(Schema.String),
    pin: Schema.optionalKey(Schema.Boolean),
    arc: Schema.optionalKey(Schema.Struct({ strength: Schema.Finite, peak: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))) })),
});

type Place = Readonly<Record<'left' | 'right' | 'top' | 'width' | 'height' | 'visibleHeight', number>> & { readonly element: HTMLElement };

// --- [OPERATIONS] ----------------------------------------------------------------------

const measure = (node: HTMLElement, selector = ':scope > *'): ReadonlyMap<string | HTMLElement, Place> => {
    const origin = node.getBoundingClientRect();
    const panels = [...node.querySelectorAll<HTMLElement>('[data-collapse]')].filter(({ parentElement }) => parentElement?.closest('[data-layout-transition]') === node);
    const popoverElements = new Set(node.querySelectorAll(':scope [popover], :scope [popover] *'));
    const visibleElements = [...new Set([...node.querySelectorAll<HTMLElement>(selector), ...panels])].filter((element) => element.checkVisibility() && !popoverElements.has(element));
    const isStaying = (element: HTMLElement) => element.closest('[data-ending-style]') === null;
    return new Map(
        Array.sortWith(visibleElements, isStaying, Order.Boolean).map((element) => {
            const rect = element.getBoundingClientRect();
            const { width, height } = element.matches(`[${SIZE}='surface']`) ? { width: element.offsetWidth, height: element.offsetHeight } : rect;
            return [element.dataset['layoutId'] ?? element, { element, left: rect.left - origin.left, right: rect.right - origin.right, top: rect.top - origin.top, width, height, visibleHeight: element.matches('[data-collapse][data-layout-pinned]') ? 0 : height }];
        }),
    );
};

const pin = (node: HTMLElement, { element, left, top, width, height }: Place) => {
    const keyframeAt = (x: number, y: number) => ({ position: 'absolute', margin: '0px', inset: `${y}px auto auto ${x}px`, inlineSize: `${width}px`, blockSize: `${height}px` });
    const effect = new KeyframeEffect(element, keyframeAt(0, 0), { fill: 'forwards' });
    Object.assign(new Animation(effect), { id: PIN }).finish();
    const origin = node.getBoundingClientRect();
    const current = element.getBoundingClientRect();
    effect.setKeyframes(keyframeAt(left + origin.left - current.left, top + origin.top - current.top));
    element.toggleAttribute('data-layout-pinned', true);
    if (element.matches('[data-collapse]')) {
        element.style.setProperty('--layout-cut', `${height}px`);
        element.setAttribute(SIZE, 'clip');
    }
};

const unpin = (element: HTMLElement) => {
    const pins = element.getAnimations().filter(({ id }) => id === PIN);
    pins.forEach((animation) => animation.cancel());
    element.toggleAttribute('data-layout-pinned', false);
    element.toggleAttribute(SIZE, false);
};

const path = ({ x, y }: typeof Pan.Point.Type, { strength, peak = 0.5 }: NonNullable<(typeof Args.Type)['arc']>, precision: number) => {
    const control = { x: x * (1 - peak) + y * strength, y: y * (1 - peak) - x * strength };
    const steps = Math.max(1, Math.ceil(Math.sqrt(Math.hypot(x - 2 * control.x, y - 2 * control.y) / (4 * precision))));
    return Array.makeBy(steps + 1, (step) => {
        const remaining = 1 - step / steps;
        const bend = 2 * remaining * (1 - remaining);
        return `${remaining ** 2 * x + bend * control.x}px ${remaining ** 2 * y + bend * control.y}px`;
    });
};

const resize = (from: Place, to: Place, { size, feather, isRightToLeft, precision, timing }: { readonly size: 'clip' | 'surface'; readonly feather: number; readonly isRightToLeft: boolean; readonly precision: number; readonly timing: KeyframeAnimationOptions }) => {
    const { element } = to;
    const { borderRadius, borderTopLeftRadius } = getComputedStyle(element);
    const clipInsets = { [`--layout-clip-${isRightToLeft ? 'left' : 'right'}`]: to.width - from.width, '--layout-clip-bottom': to.visibleHeight - from.visibleHeight };
    const { changes, unit, variables } = {
        clip: { changes: clipInsets, unit: 'px', variables: { '--layout-radius': borderRadius, '--layout-feather': `${feather}px` } },
        surface: {
            changes: { '--layout-grow-x': from.width - to.width, '--layout-grow-y': from.height - to.height },
            unit: '',
            variables: { '--layout-radius': element.matches(`[${SIZE}='surface']`) ? element.style.getPropertyValue('--layout-radius') : borderTopLeftRadius, '--layout-origin': isRightToLeft ? '100% 0' : '0 0', '--layout-width': `${to.width}`, '--layout-height': `${to.height}` },
        },
    }[size];
    if (Object.values(changes).some((change) => Math.abs(change) > precision)) {
        const frames = Record.map(changes, (change) => [`${change}${unit}`, `0${unit}`]);
        element.setAttribute(SIZE, size === 'clip' && feather > 0 ? 'clip feather' : size);
        Object.entries(variables).forEach(([name, value]) => {
            element.style.setProperty(name, value);
        });
        element.animate(frames, { ...timing, id: RESIZE, composite: 'add' }).addEventListener('finish', () => {
            const isSettled = element.matches(':not([data-layout-pinned])') && element.getAnimations().every(({ id }) => id !== RESIZE);
            element.toggleAttribute(SIZE, !isSettled);
        });
    }
};

const stream = attach<typeof Args.Type, never>(
    Effect.fnUntraced(function* ({ node, latest }) {
        const snapshot = MutableRef.make<{ readonly places: ReturnType<typeof measure>; readonly canTravel: boolean }>({ places: new Map(), canTravel: false });
        const settle = () => {
            const { transition = 'spatial', size = 'instant', feather = 0, selector, when = '*', pin: isPinning = false, arc } = latest();
            const { places, canTravel } = MutableRef.get(snapshot);
            const isRightToLeft = node.matches(':dir(rtl)');
            const edge = isRightToLeft ? 'right' : 'left';
            const precision = 0.5 / (node.ownerDocument.defaultView?.devicePixelRatio ?? 1);
            const timing = MotionToken.timing(node, transition);
            node.querySelectorAll<HTMLElement>('[data-layout-pinned]:not([data-ending-style])').forEach(unpin);
            places
                .values()
                .filter(({ element }) => element.isConnected && element.matches(`${isPinning ? '' : '[data-collapse]'}[data-ending-style]:not([data-layout-pinned])`))
                .forEach((place) => pin(node, place));
            const currentPlaces = canTravel && node.matches(when) && MotionToken.hasTravel(node) ? [...measure(node, selector)] : [];
            const startOf = (id: string | HTMLElement, to: Place) => places.get(id) ?? (to.element.matches('[data-collapse]:is([data-starting-style], [data-presence="added"])') ? { ...to, visibleHeight: 0 } : undefined);
            const moves = new Map<Element, { readonly from: Place; readonly to: Place; readonly x: number; readonly y: number }>(currentPlaces.flatMap(([id, to]) => Array.fromNullishOr(startOf(id, to)).map((from) => [to.element, { from, to, x: from[edge] - to[edge], y: from.top - to.top }])));
            const shiftOf = (element: Element | null): typeof Pan.Point.Type => (element === null || element === node ? { x: 0, y: 0 } : (moves.get(element) ?? shiftOf(element.parentElement)));
            moves.forEach(({ from, to, x, y }, element) => {
                const ancestor = shiftOf(element.parentElement);
                const shift = { x: x - ancestor.x, y: y - ancestor.y };
                const sizeMode = element.matches('[data-collapse]') ? 'clip' : size;
                if (Math.max(Math.abs(shift.x), Math.abs(shift.y)) > precision) {
                    element.animate({ translate: arc === undefined ? [`${shift.x}px ${shift.y}px`, '0px 0px'] : path(shift, arc, precision) }, { ...timing, composite: 'add' });
                }
                if (sizeMode !== 'instant') {
                    resize(from, to, { size: sizeMode, feather, isRightToLeft, precision, timing });
                }
            });
        };
        node.toggleAttribute('data-layout-transition', true);
        yield* Renderer.onFlush({
            before: () => {
                const { selector, when = '*' } = latest();
                MutableRef.set(snapshot, { places: measure(node, selector), canTravel: node.matches(when) });
            },
            after: settle,
        });
        return Function.constVoid;
    }),
);

const LayoutTransition = Object.assign(Mount.makeStream('LayoutTransition', { args: Args }, stream), { Args, stream, identity: (id: string) => ({ 'data-layout-id': id }) as const });

// --- [EXPORTS] -------------------------------------------------------------------------

export { LayoutTransition };
