import { Array, Effect, Number, Option, Order, Queue, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Messages } from '#/messages';

// --- [CONSTANTS] -----------------------------------------------------------------------

const slide = 'data-carousel-slide';

const undetermined = new Intl.Locale('und');

// --- [MODELS] --------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Settled: { index: Schema.Int }, Requested: { index: Schema.Int } });

const Events = UiSchema.TaggedEnum({ Moved: { index: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Track = Mount.makeStream('CarouselTrack', { args: { selected: Schema.Int } }, (node: HTMLElement, _, changes) => {
    const slides = () => Array.fromIterable(node.querySelectorAll<HTMLElement>(`[${slide}]`));
    const offset = (element: HTMLElement) => {
        const edge = node.matches(':dir(rtl)') ? 'right' : 'left';
        return element.getBoundingClientRect()[edge] - node.getBoundingClientRect()[edge];
    };
    return Stream.merge(
        changes.pipe(
            Stream.zipWithIndex,
            Stream.tap(([{ selected }, count]) =>
                Effect.sync(() =>
                    Option.map(Array.get(slides(), selected), (target) => {
                        node.scrollTo({ left: node.scrollLeft + offset(target), behavior: count === 0 ? 'instant' : 'auto' });
                    }),
                ),
            ),
            Stream.drain,
        ),
        Stream.callback<number>((queue) =>
            Effect.gen(function* () {
                const signal = yield* Effect.abortSignal;
                node.addEventListener(
                    'scrollend',
                    () => {
                        Array.match(slides(), {
                            onEmpty: () => undefined,
                            onNonEmpty: (present) =>
                                Queue.offerUnsafe(
                                    queue,
                                    Array.min(
                                        Array.map(present, (element, index) => ({ index, distance: Math.abs(offset(element)) })),
                                        Order.Struct({ distance: Order.Number, index: Order.Number }),
                                    ).index,
                                ),
                        });
                    },
                    { signal },
                );
            }),
        ).pipe(Stream.map((index) => Message.Settled({ index }))),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Carousel = Html.component({
    name: 'Carousel',
    props: Schema.Struct({ count: Schema.Int.check(Schema.isGreaterThan(0)), selected: Schema.Int }),
    model: Schema.Struct({ current: Schema.Int }),
    message: Message,
    events: Events,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: ($) => ({ current: $.props.selected }),
    update: {
        Settled: ($, { index }) => $.set({ current: index }).emit(...(index === $.props.selected ? [] : [Events.Moved({ index })])),
        Requested: ($, { index }) => $.set($.model).emit(Events.Moved({ index })),
    },
    parts: (p, model) => {
        const { count, selected } = p.props;
        const messages = Messages.builtin(p.reads.locale ?? undetermined);
        const step = (label: string, by: 1 | -1) =>
            p.part('button', (b) =>
                b.attrs({ type: 'button', 'aria-label': label, 'aria-controls': p.id('viewport') }).on('click', () => {
                    const index = Number.clamp(selected + by, { minimum: 0, maximum: count - 1 });
                    return index === selected ? undefined : Message.Requested({ index });
                }),
            );
        return {
            first: selected === 0,
            last: selected === count - 1,
            root: p.part((b) => b.attrs({ 'aria-roledescription': messages.carousel, 'data-carousel': '' })),
            viewport: p.part('div', (b) => b.attrs({ id: p.id('viewport'), 'data-carousel-viewport': '' }).onMount(Track({ selected }))),
            slide: p.part((b, index: number) =>
                b.attrs({
                    role: 'group',
                    'aria-roledescription': messages.slide,
                    'aria-label': messages.position({ position: index + 1, count }),
                    [slide]: '',
                    inert: index === model.current ? undefined : '',
                }),
            ),
            status: p.part((b) => b.attr('role', 'status').children(messages.position({ position: model.current + 1, count }))),
            previous: step(messages.previous, -1),
            next: step(messages.next, 1),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carousel };
