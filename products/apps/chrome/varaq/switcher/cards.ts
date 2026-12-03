import { Effect, Option } from 'effect';
import { message } from '#/locale';
import { type Live, type Open, shown, Switcher } from '#/switcher/state';
import type { Card } from '#/tabs/recency';
import type { Thumbnail } from '#/thumbnails/store';

// --- [TYPES] ---------------------------------------------------------------------------

interface Place {
    readonly x: number;
    readonly turn: number;
    readonly size: number;
    readonly tier: number;
}
interface Strip {
    readonly cards: HTMLElement;
    readonly query: HTMLInputElement;
    readonly stamped: ReadonlyMap<number, HTMLElement>;
    readonly inline: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const STACK = { most: 3, tilt: 66, step: 22.36, size: 0.9, shrink: 0.07, perspective: 640, gap: 14, edge: 14, widest: 960 } as const;
const MORE = new Intl.NumberFormat(browser.i18n.getUILanguage(), { signDisplay: 'always' });
const STATES = new Intl.ListFormat(browser.i18n.getUILanguage(), { type: 'unit' });

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLACES]

const sizeOf = (tier: number): number => STACK.size - STACK.shrink * (tier - 1);

const span = (inline: number, flat: number): number => flat * inline + (flat - 1) * STACK.gap;

const turned = (inline: number) => {
    const angle = (STACK.tilt * Math.PI) / 180;
    const across = (inline / 2) * Math.cos(angle);
    const depth = ((inline / 2) * Math.sin(angle)) / STACK.perspective;
    return { near: across / (1 - depth), far: across / (1 + depth) };
};

const extent = (inline: number, flat: number, tiers: number): number => {
    const { near, far } = turned(inline);
    return span(inline, flat) / 2 + (tiers > 0 ? STACK.gap + (near + far) * sizeOf(1) + (tiers - 1) * STACK.step : 0);
};

const reach = (inline: number, flat: number, count: number): number => extent(inline, flat, Math.min(STACK.most, count - flat)) + STACK.edge;

const capacity = (inline: number, available: number, count: number): number => Array.from({ length: count }, (_, index) => index + 1).findLast((flat) => 2 * reach(inline, flat, count) <= Math.min(available, STACK.widest)) ?? 1;

const place = ({ count, total, selected, first, inline, available }: Readonly<Record<'available' | 'count' | 'first' | 'inline' | 'selected' | 'total', number>>) => {
    const flat = capacity(inline, available, count);
    const start = Math.max(0, Math.min(Math.max(first, selected - flat + 1), selected, count - flat));
    const places = Array.from({ length: count }, (_, index): Place => {
        const tier = Math.max(0, start - index, index - start - flat + 1);
        const side = Math.sign(index - start);
        return tier === 0
            ? { x: (index - start) * (inline + STACK.gap) + (inline - span(inline, flat)) / 2, turn: 0, size: 1, tier }
            : { x: side * (extent(inline, flat, tier) - turned(inline).near * sizeOf(tier)), turn: -side * STACK.tilt, size: sizeOf(tier), tier };
    });
    return { places, first: start, width: 2 * reach(inline, capacity(inline, available, total), total) };
};

// --- [FACES]

const named = ({ tab }: Card) => ({ title: tab.title ?? '', host: URL.parse(tab.url ?? '')?.hostname ?? '' });

const favicon = ({ tab }: Card, size: number): string => new URL(`?${new URLSearchParams({ pageUrl: tab.url ?? '', size: `${size}` })}`, browser.runtime.getURL('_favicon/')).href;

const faces = (cards: readonly Card[], thumbnails: ReadonlyMap<number, Thumbnail>): ReadonlyMap<number, Thumbnail> =>
    new Map(
        cards.flatMap(({ tab }) =>
            Option.fromUndefinedOr(thumbnails.get(tab.id)).pipe(
                Option.filter(({ url }) => URL.parse(url)?.origin === URL.parse(tab.url ?? '')?.origin),
                Option.map((thumbnail) => [tab.id, thumbnail] as const),
                Option.toArray,
            ),
        ),
    );

// --- [ELEMENTS]

const write = (root: ParentNode, written: Readonly<Record<string, Partial<Pick<HTMLImageElement, 'hidden' | 'src' | 'textContent'>>>>): void => {
    Object.entries(written).forEach(([selector, properties]) => {
        root.querySelectorAll(selector).forEach((element) => {
            Object.assign(element, Object.fromEntries(Object.entries(properties).filter(([name, value]) => value !== Reflect.get(element, name))));
        });
    });
};

const stamp = Effect.fnUntraced(function* (open: Open['cards']) {
    const cards = yield* Effect.fromNullishOr(document.querySelector('ol'));
    const query = yield* Effect.fromNullishOr(document.querySelector('input'));
    const template = yield* Effect.fromNullishOr(document.querySelector('template'));
    const stamped = yield* Effect.forEach(open, ({ tab }) => Effect.map(Effect.fromNullishOr(document.importNode(template.content, true).querySelector('li')), (element) => [tab.id, element] as const));
    cards.append(...stamped.map(([, element]) => element));
    cards.style.setProperty('--perspective', `${STACK.perspective}px`);
    Object.assign(cards, { ariaLabel: message('cards') });
    Object.assign(query, { ariaLabel: message('query'), placeholder: message('query') });
    return { cards, query, stamped: new Map(stamped), inline: Number.parseFloat(getComputedStyle(stamped[0][1]).inlineSize) } satisfies Strip;
});
