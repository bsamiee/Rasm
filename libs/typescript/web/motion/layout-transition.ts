import { Array, Effect, MutableRef, Schema, Stream } from 'effect';
import { Mount, Renderer } from 'effect/ui';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const SUBPIXEL = 0.5;

const ARC_POINTS = 16;

const PINNED = ['position', 'inset', 'inline-size', 'block-size', 'margin', 'clip-path', '--clip-left', '--clip-right', '--clip-bottom'] as const;

const CLIP = 'layout-clip';

const LEAVING = '[data-ending-style]:not([data-pinned])';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    transition: Schema.optionalKey(MotionToken),
    size: Schema.optionalKey(Schema.Literals(['instant', 'clip', 'scale'])),
    select: Schema.optionalKey(Schema.String),
    pin: Schema.optionalKey(Schema.Boolean),
    arc: Schema.optionalKey(Schema.Struct({ strength: Schema.Finite, peak: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const measure = (node: HTMLElement, select = ':scope > *') => {
    const origin = node.getBoundingClientRect();
    const panels = Array.fromIterable(node.querySelectorAll<HTMLElement>('[data-collapse]')).filter((panel) => panel.parentElement?.closest('[data-layout-transition]') === node);
    const lifted = new Set(node.querySelectorAll(':scope [popover], :scope [popover] *'));
    return new Map(
        Array.dedupe([...node.querySelectorAll<HTMLElement>(select), ...panels]).flatMap((element) => {
            const { left, top, width, height } = element.getBoundingClientRect();
            const shown = element.matches('[data-collapse][data-pinned]') ? 0 : height;
            return element.checkVisibility() && !lifted.has(element) ? [[element.dataset['layoutId'] ?? element, { element, shown, box: new DOMRect(left - origin.left, top - origin.top, width, height) }] as const] : [];
        }),
    );
};

const pin = (node: HTMLElement, element: HTMLElement, box: DOMRect) => {
    const place = (left: number, top: number) => element.style.setProperty('inset', `${top}px auto auto ${left}px`);
    Object.assign(element.style, { position: 'absolute', inlineSize: `${box.width}px`, blockSize: `${box.height}px`, margin: '0px' });
    place(0, 0);
    const origin = node.getBoundingClientRect();
    const placed = element.getBoundingClientRect();
    place(box.left + origin.left - placed.left, box.top + origin.top - placed.top);
    element.toggleAttribute('data-pinned', true);
    if (element.matches('[data-collapse]')) {
        Object.entries({ left: 0, right: 0, bottom: box.height }).forEach(([side, cut]) => {
            element.style.setProperty(`--clip-${side}`, `${cut}px`);
        });
        element.style.setProperty('clip-path', 'inset(0px 0px 100%)');
    }
};

const unpin = (element: HTMLElement) => {
    PINNED.forEach((property) => {
        element.style.removeProperty(property);
    });
    element.toggleAttribute('data-pinned', false);
};

const path = (x: number, y: number, arc: (typeof Options.Type)['arc']) =>
    arc === undefined
        ? [`${x}px ${y}px`, '0px 0px']
        : Array.makeBy(ARC_POINTS, (at) => {
              const { strength, peak = 0.5 } = arc;
              const left = 1 - at / (ARC_POINTS - 1);
              const bend = 2 * left * (1 - left);
              return `${left ** 2 * x + bend * (x * (1 - peak) + y * strength)}px ${left ** 2 * y + bend * (y * (1 - peak) - x * strength)}px`;
          });

const stream = (node: HTMLElement, args: typeof Options.Type, changes: Stream.Stream<typeof Options.Type> = Stream.succeed(args)): Stream.Stream<never> =>
    Stream.callback<never>(
        Effect.fnUntraced(function* () {
            const latest = MutableRef.make(args);
            const before = MutableRef.make<ReturnType<typeof measure>>(new Map());
            node.toggleAttribute('data-layout-transition', true);
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => MutableRef.set(latest, next))),
                Effect.forkScoped,
            );
            yield* Renderer.onFlush({
                before: () => {
                    MutableRef.set(before, measure(node, MutableRef.get(latest).select));
                },
                after: () => {
                    const { transition = 'spatial', size = 'instant', select, pin: pins = false, arc } = MutableRef.get(latest);
                    const timing = MotionToken.timing(node, transition);
                    const held = MutableRef.get(before);
                    node.querySelectorAll<HTMLElement>('[data-pinned]:not([data-ending-style])').forEach(unpin);
                    held.values()
                        .filter(({ element }) => element.isConnected && element.matches(pins ? LEAVING : `[data-collapse]${LEAVING}`))
                        .forEach(({ element, box }) => pin(node, element, box));
                    const shifted = (MotionToken.hasTravel(node) ? [...measure(node, select)] : []).flatMap(([id, to]) =>
                        Array.fromNullishOr(held.get(id) ?? (to.element.matches('[data-collapse]:is([data-starting-style], [data-presence="added"])') ? { ...to, shown: 0 } : undefined)).map((from) => {
                            const clips = size === 'clip';
                            const width = to.box.width - from.box.width;
                            const height = to.box.height - from.box.height;
                            const isRightToLeft = getComputedStyle(to.element).direction === 'rtl';
                            const across = size === 'scale' ? 0.5 : Number(isRightToLeft);
                            return {
                                element: to.element,
                                x: from.box.left - to.box.left - width * across,
                                y: from.box.top - to.box.top - (size === 'scale' ? height / 2 : 0),
                                scale: size === 'scale' && Math.max(Math.abs(width), Math.abs(height)) > SUBPIXEL ? [`${from.box.width / to.box.width} ${from.box.height / to.box.height}`, '1 1'] : [],
                                clip: { left: clips && isRightToLeft ? width : 0, right: clips && !isRightToLeft ? width : 0, bottom: clips || to.element.matches('[data-collapse]') ? to.shown - from.shown : 0 },
                            };
                        }),
                    );
                    const shifts = new Map<Element, { readonly x: number; readonly y: number }>(shifted.map(({ element, x, y }) => [element, { x, y }]));
                    const carried = (element: Element | null): { readonly x: number; readonly y: number } => (element === null || element === node ? { x: 0, y: 0 } : (shifts.get(element) ?? carried(element.parentElement)));
                    shifted
                        .map((change) => {
                            const ancestor = carried(change.element.parentElement);
                            return { ...change, x: change.x - ancestor.x, y: change.y - ancestor.y };
                        })
                        .filter(({ x, y, scale }) => Array.isReadonlyArrayNonEmpty(scale) || Math.max(Math.abs(x), Math.abs(y)) > SUBPIXEL)
                        .forEach(({ element, x, y, scale }) => {
                            element.animate({ translate: path(x, y, arc), ...(Array.isReadonlyArrayNonEmpty(scale) && { scale }) }, { ...timing, composite: 'add' });
                        });
                    shifted
                        .filter(({ clip }) => Object.values(clip).some((cut) => Math.abs(cut) > SUBPIXEL))
                        .forEach(({ element, clip: { left, right, bottom } }) => {
                            element.style.setProperty('clip-path', `inset(0px var(--clip-right) var(--clip-bottom) var(--clip-left) round ${getComputedStyle(element).borderRadius})`);
                            element.animate({ '--clip-left': [`${left}px`, '0px'], '--clip-right': [`${right}px`, '0px'], '--clip-bottom': [`${bottom}px`, '0px'] }, { ...timing, id: CLIP, composite: 'add' }).addEventListener('finish', () => {
                                if (element.matches(':not([data-pinned])') && element.getAnimations().every(({ id }) => id !== CLIP)) {
                                    element.style.removeProperty('clip-path');
                                }
                            });
                        });
                },
            });
        }),
    );

const LayoutTransition = Object.assign(Mount.makeStream('LayoutTransition', { args: Options }, stream), { Options, stream, identity: (id: string) => ({ 'data-layout-id': id }) as const });

// --- [EXPORTS] -------------------------------------------------------------------------

export { LayoutTransition };
