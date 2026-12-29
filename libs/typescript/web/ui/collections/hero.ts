import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { Array, Number, Predicate, Schema, Tuple } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlMount } from 'effect/ui/html';
import type { Collection } from '#/collection';
import type { Localized } from '#/localized';
import { Part } from '#/part';

// --- [TYPES] ---------------------------------------------------------------------------

const Length = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const Geometry = Schema.Struct({
    initialCapacity: Schema.optional(Schema.Int.check(Schema.isGreaterThan(0))),
    width: Schema.Finite.check(Schema.isGreaterThan(0)),
    neighborScale: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1, exclusiveMinimum: true })),
    gap: Schema.Union([Length, Schema.Struct({ hero: Length, neighbors: Length, pair: Schema.optional(Length) })]),
    align: Schema.optional(Schema.Literals(['nearest', 'center'])),
    margin: Schema.optional(Schema.Natural),
    axis: Schema.optional(Schema.Literals(['inline', 'block'])),
});

const Message = UiSchema.TaggedEnum({ Resized: { width: Schema.Finite, height: Schema.Finite }, ChangedProps: {}, StartedPress: {}, EndedPress: {} });

type CollectionHero<Item> = typeof Geometry.Type & { readonly isPair?: ((previous: Item, next: Item) => boolean) | undefined };

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate(
    'en',
    { previousItems: (count: number, format: Format) => format.count(count, { one: 'previous item', other: 'previous items' }), nextItems: (count: number, format: Format) => format.count(count, { one: 'next item', other: 'next items' }) },
    { ar: { previousItems: (count, format) => `${format.number(count)} من العناصر السابقة`, nextItems: (count, format) => `${format.number(count)} من العناصر التالية` }, fa: { previousItems: (count, format) => `${format.number(count)} مورد قبلی`, nextItems: (count, format) => `${format.number(count)} مورد بعدی` } },
);

interface Viewport {
    readonly count: number;
    readonly activeIndex: number;
    readonly availableSize?: number | null | undefined;
    readonly startIndex?: number | undefined;
    readonly isPair?: ((previous: number, next: number) => boolean) | undefined;
}

const fit = ({ width, neighborScale, gap, initialCapacity = 7, align = 'nearest', margin = 1 }: typeof Geometry.Type, { count, activeIndex, availableSize = null, startIndex: previousStart = 0 }: Viewport) => {
    const gaps = Predicate.isNumber(gap) ? { hero: gap, neighbors: gap } : gap;
    const capacity = availableSize === null ? initialCapacity : Number.max(1, Math.floor((availableSize - width - 2 * gaps.hero + 2 * gaps.neighbors) / (width * neighborScale + gaps.neighbors)) + 1);
    const inSight = Number.min(margin, Math.floor((capacity - 1) / 2));
    const nearestStart = Number.clamp(previousStart, { minimum: activeIndex - capacity + 1 + inSight, maximum: activeIndex - inSight });
    const startIndex = Number.clamp(align === 'center' ? activeIndex - Math.floor(capacity / 2) : nearestStart, { minimum: 0, maximum: Number.max(0, count - capacity) });
    const visibleCount = Number.min(capacity, count - startIndex);
    return { gaps, capacity, startIndex, visibleCount };
};

const computeLayout = (geometry: typeof Geometry.Type, viewport: Viewport) => {
    const { width, neighborScale, align } = geometry;
    const { activeIndex, count, availableSize = null, isPair } = viewport;
    const { gaps, capacity, startIndex, visibleCount } = fit(geometry, viewport);
    const [size, boxes] = Array.mapAccum(
        Array.Array.from({ length: visibleCount }, (_, index) => startIndex + index),
        0,
        (previousEnd, index) => {
            const isPaired = index > startIndex && isPair?.(index - 1, index) === true;
            const spacing = index === activeIndex || index - 1 === activeIndex ? gaps.hero : gaps.neighbors;
            const start = index === startIndex ? 0 : previousEnd + (isPaired ? (gaps.pair ?? gaps.neighbors / 2) : spacing);
            const scale = index === activeIndex ? 1 : neighborScale;
            const end = start + width * scale;
            return Tuple.make(end, { index, scale, isPaired, start, end });
        },
    );
    const activeBox = boxes.find(({ index }) => index === activeIndex);
    const origin = activeBox !== undefined && (align === 'center' || availableSize === null) ? (activeBox.start + activeBox.end) / 2 : size / 2;
    return {
        startIndex,
        capacity,
        size,
        previousCount: startIndex,
        nextCount: count - startIndex - visibleCount,
        items: boxes.map(({ index, scale, start, end }) => ({ index, scale, offset: index - activeIndex, position: (start + end) / 2 - origin })),
        pairs: Array.zip(boxes, boxes.slice(1))
            .filter(([, next]) => next.isPaired)
            .map(([previous, next]) => ({ index: previous.index, position: (previous.start + next.end) / 2 - origin, size: next.end - previous.start })),
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const HeroViewport = Html.component({ name: 'CollectionHero', props: Schema.Struct({ geometry: Geometry, count: Schema.Int, activeIndex: Schema.Int }), model: Schema.Struct({ availableSize: Schema.NullOr(Schema.Finite), startIndex: Schema.Int, pressedIndex: Schema.NullOr(Schema.Int) }), message: Message }).make({
    init: ($) => ({ availableSize: null, startIndex: fit($.props.geometry, $.props).startIndex, pressedIndex: null }),
    onPropsChange: () => Message.ChangedProps(),
    update: ($, message) => {
        const { geometry, count, activeIndex } = $.props;
        const model = Message.match(message, { Resized: ({ width, height }) => ({ ...$.model, availableSize: geometry.axis === 'block' ? height : width }), ChangedProps: () => $.model, StartedPress: () => ({ ...$.model, pressedIndex: activeIndex }), EndedPress: () => ({ ...$.model, pressedIndex: null }) });
        return $.set({ ...model, startIndex: model.pressedIndex === null ? fit(geometry, { ...model, count, activeIndex }).startIndex : model.startIndex });
    },
    parts: (p, { availableSize, startIndex, pressedIndex }) => ({
        availableSize,
        startIndex,
        activeIndex: Number.clamp(pressedIndex ?? p.props.activeIndex, { minimum: 0, maximum: Number.max(0, p.props.count - 1) }),
        viewport: p.part('div', (viewport) =>
            viewport
                .on('pointerdown', Message.StartedPress())
                .on('pointerup', Message.EndedPress())
                .on('pointercancel', Message.EndedPress())
                .on('pointerleave', Message.EndedPress())
                .onMount(HtmlMount.Size().pipe(Mount.map(Message.Resized))),
        ),
    }),
});

const draw = <Item, Msg, R>(h: Localized<Msg>, { isPair, ...geometry }: CollectionHero<Item>, collection: Collection<Item, Msg, R>) => {
    const { rows, current } = collection;
    const messages = texts(h.reads.locale);
    const format = Format.of(h.reads.locale ?? messages.locale);
    return HeroViewport(h, {
        props: {
            geometry,
            count: rows.length,
            activeIndex: Number.max(
                0,
                rows.findIndex(({ id }) => id === current),
            ),
        },
        view: ({ viewport, availableSize, startIndex, activeIndex }) => {
            const layout = computeLayout(geometry, {
                count: rows.length,
                activeIndex,
                availableSize,
                startIndex,
                isPair: (previousIndex, nextIndex) => {
                    const previous = rows[previousIndex];
                    const next = rows[nextIndex];
                    return previous !== undefined && next !== undefined && isPair?.(previous.item, next.item) === true;
                },
            });
            const drawOverflow = (side: 'previous' | 'next', count: number, targetIndex: number) => {
                const button = Part(h.button.attrs({ type: 'button', class: `part-Hero-${side}` }), 'button', { size: 's' })
                    .attr('data-empty', count === 0 ? '' : undefined)
                    .children(h.span.attr('data-visually-hidden', '').children(messages[`${side}Items`](count)), h.span.attr('aria-hidden', 'true').children(format.number(count)));
                return Array.match(rows.slice(targetIndex, targetIndex + 1), { onEmpty: () => button, onNonEmpty: ([row]) => collection.rowTrigger(button, row.id) });
            };
            return h.div.attrs({ class: 'part-Hero-root', 'data-axis': geometry.axis ?? 'inline' }).children(
                drawOverflow('previous', layout.previousCount, Number.max(0, activeIndex - layout.capacity)),
                viewport(h.div.class('part-Hero-viewport')).children(
                    collection
                        .root(h.div.attrs({ class: 'part-Hero-track', role: 'listbox' }), geometry.axis ?? 'inline')
                        .style({ '--hero-size': `${geometry.width}px` })
                        .children(
                            layout.pairs.map(({ index, position, size }) =>
                                h.span
                                    .key(`pair-${index}`)
                                    .attrs({ class: 'part-Hero-pair', 'aria-hidden': 'true' })
                                    .style({ '--item-position': `${position}px`, '--pair-size': `${size}px` }),
                            ),
                            layout.items.flatMap(({ index, scale, offset, position }) =>
                                Array.fromNullishOr(rows[index]).map(({ id }) =>
                                    collection
                                        .row(h.div.key(id).attrs({ class: 'part-Hero-item', role: 'option' }), id)
                                        .style({ '--item-position': `${position}px`, '--item-scale': `${scale}`, '--offset': `${offset}` })
                                        .children(collection.item(id)),
                                ),
                            ),
                        ),
                ),
                drawOverflow('next', layout.nextCount, Number.min(rows.length - 1, activeIndex + layout.capacity)),
            );
        },
    });
};

const CollectionHero = Object.assign(<Item, Msg, R = never>(options: CollectionHero<Item>) => ({ draw: (h: Localized<Msg>, collection: Collection<Item, Msg, R>) => draw(h, options, collection) }), { computeLayout });

// --- [EXPORTS] -------------------------------------------------------------------------

export { CollectionHero };
