import { Array, Effect, MutableRef, Schema, Stream } from 'effect';
import { Mount, Renderer } from 'effect/ui';
import { MotionToken } from '#/token';

// --- [VALUES] --------------------------------------------------------------------------

const SUBPIXEL = 0.5;

const ARC_POINTS = 16;

const PINNED = ['position', 'inset', 'inline-size', 'block-size', 'margin'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    transition: Schema.optionalKey(MotionToken),
    size: Schema.optionalKey(Schema.Literals(['instant', 'reflow', 'scale'])),
    select: Schema.optionalKey(Schema.String),
    pin: Schema.optionalKey(Schema.Boolean),
    arc: Schema.optionalKey(Schema.Struct({ strength: Schema.Finite, peak: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))) })),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const measure = (node: HTMLElement, select = ':scope > *') => {
    const origin = node.getBoundingClientRect();
    return new Map(
        Array.fromIterable(node.querySelectorAll<HTMLElement>(select)).flatMap((element) => {
            const { left, top, width, height } = element.getBoundingClientRect();
            return element.checkVisibility() ? [[element.dataset['layoutId'] ?? element, { element, box: new DOMRect(left - origin.left, top - origin.top, width, height) }] as const] : [];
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
            const resizing = MutableRef.make<readonly Animation[]>([]);
            const moved = () =>
                measure(node, MutableRef.get(latest).select)
                    .entries()
                    .flatMap(([id, { element, box }]) => Array.fromNullishOr(MutableRef.get(before).get(id)).map((held) => ({ element, from: held.box, to: box, resized: Math.max(Math.abs(held.box.width - box.width), Math.abs(held.box.height - box.height)) > SUBPIXEL })))
                    .toArray();
            yield* changes.pipe(
                Stream.runForEach((next) => Effect.sync(() => MutableRef.set(latest, next))),
                Effect.forkScoped,
            );
            yield* Renderer.onFlush({
                before: () => {
                    MutableRef.set(before, measure(node, MutableRef.get(latest).select));
                },
                after: () => {
                    const { transition = 'spatial', size = 'instant', pin: pins = false, arc } = MutableRef.get(latest);
                    const timing = MotionToken.timing(node, transition);
                    const travels = MotionToken.hasTravel(node);
                    MutableRef.get(resizing).forEach((animation) => animation.cancel());
                    node.querySelectorAll<HTMLElement>('[data-pinned]:not([data-ending-style])').forEach(unpin);
                    MutableRef.get(before)
                        .values()
                        .filter(({ element }) => pins && element.isConnected && element.matches('[data-ending-style]:not([data-pinned])'))
                        .forEach(({ element, box }) => pin(node, element, box));
                    MutableRef.set(resizing, travels && size === 'reflow' ? moved().flatMap(({ element, from, to, resized }) => (resized ? [element.animate({ boxSizing: ['border-box', 'border-box'], width: [`${from.width}px`, `${to.width}px`], height: [`${from.height}px`, `${to.height}px`] }, timing)] : [])) : []);
                    const scales = size === 'scale';
                    const anchor = scales ? 0.5 : 0;
                    const shifted = (travels ? moved() : []).map((change) => ({ ...change, x: change.from.left - change.to.left + (change.from.width - change.to.width) * anchor, y: change.from.top - change.to.top + (change.from.height - change.to.height) * anchor }));
                    const shifts = new Map<Element, { readonly x: number; readonly y: number }>(shifted.map(({ element, x, y }) => [element, { x, y }]));
                    const carried = (element: Element | null): { readonly x: number; readonly y: number } => (element === null || element === node ? { x: 0, y: 0 } : (shifts.get(element) ?? carried(element.parentElement)));
                    shifted
                        .map((change) => {
                            const ancestor = carried(change.element.parentElement);
                            return { ...change, x: change.x - ancestor.x, y: change.y - ancestor.y, scaled: scales && change.resized };
                        })
                        .filter(({ x, y, scaled }) => scaled || Math.max(Math.abs(x), Math.abs(y)) > SUBPIXEL)
                        .forEach(({ element, from, to, x, y, scaled }) => {
                            element.animate({ translate: path(x, y, arc), ...(scaled && { scale: [`${from.width / to.width} ${from.height / to.height}`, '1 1'] }) }, { ...timing, composite: 'add' });
                        });
                },
            });
        }),
    );

const LayoutTransition = Object.assign(Mount.makeStream('LayoutTransition', { args: Options }, stream), { Options, stream, identity: (id: string) => ({ 'data-layout-id': id }) as const });

// --- [EXPORTS] -------------------------------------------------------------------------

export { LayoutTransition };
