import { translate } from '@rasm/intl/translate';
import { Array, Effect, MutableRef, Number, Option, Order, Result, Schema, Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const slide = 'data-carousel-slide';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Rested: { index: Schema.Int }, Requested: { index: Schema.Int } });

const Events = UiSchema.TaggedEnum({ Moved: { index: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const texts = translate('en', { carousel: 'carousel', slide: 'slide', previous: 'Previous slide', next: 'Next slide' }, { ar: { carousel: 'عرض شرائح', slide: 'شريحة', previous: 'الشريحة السابقة', next: 'الشريحة التالية' }, fa: { carousel: 'نمایش اسلاید', slide: 'اسلاید', previous: 'اسلاید قبلی', next: 'اسلاید بعدی' } });

const Track = Mount.makeStream('CarouselTrack', { args: { selected: Schema.Int } }, (node: HTMLElement, _, changes) => {
    const slides = () => Array.fromIterable(node.querySelectorAll<HTMLElement>(`[${slide}]`));
    const offset = () => {
        const edge = node.matches(':dir(rtl)') ? ('right' as const) : ('left' as const);
        const origin = node.getBoundingClientRect()[edge];
        return (element: HTMLElement, from = 0) => from + element.getBoundingClientRect()[edge] - origin;
    };
    const asked = MutableRef.make(Option.none<number>());
    const show = (index: number, behavior: ScrollBehavior) =>
        Array.get(slides(), index).pipe(
            Option.map((target) => {
                const from = node.scrollLeft;
                node.scrollTo({ left: offset()(target, from), behavior });
                return node.scrollLeft !== from;
            }),
            Option.getOrElse(() => false),
        );
    return Stream.mergeAll(
        [
            changes.pipe(
                Stream.zipWithIndex,
                Stream.tap(([{ selected }, count]) =>
                    Effect.sync(() => {
                        MutableRef.set(asked, Option.some(selected));
                        show(selected, count === 0 ? 'instant' : 'auto');
                    }),
                ),
                Stream.drain,
            ),
            ...(['pointerdown', 'wheel', 'keydown'] as const).map((type) =>
                Stream.fromEventListener(node, type, { passive: true }).pipe(
                    Stream.tap(() => Effect.sync(() => MutableRef.set(asked, Option.none()))),
                    Stream.drain,
                ),
            ),
            Stream.fromEventListener(node, 'scrollend').pipe(
                Stream.filterMap(() =>
                    Array.match(slides(), {
                        onEmpty: () => Result.failVoid,
                        onNonEmpty: (present) => {
                            const distanceFromTrack = offset();
                            const { index } = Array.min(
                                Array.map(present, (element, at) => ({ index: at, distance: Math.abs(distanceFromTrack(element)) })),
                                Order.Struct({ distance: Number.Order, index: Number.Order }),
                            );
                            const cutShort = Option.exists(MutableRef.getAndSet(asked, Option.none()), (wanted) => wanted !== index && show(wanted, 'instant'));
                            return cutShort ? Result.failVoid : Result.succeed(Message.Rested({ index }));
                        },
                    }),
                ),
            ),
        ],
        { concurrency: 'unbounded' },
    );
});

const Carousel = Html.component({ name: 'Carousel', props: Schema.Struct({ count: Schema.Int.check(Schema.isGreaterThan(0)), selected: Schema.Int }), model: Schema.Struct({ current: Schema.Int }), message: Message, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: ($) => ({ current: $.props.selected }),
    update: { Rested: ($, { index }) => $.set({ current: index }).emit(...(index === $.props.selected ? [] : [Events.Moved({ index })])), Requested: ($, { index }) => $.emit(Events.Moved({ index })) },
    parts: (p, model) => {
        const { count, selected } = p.props;
        const messages = texts(p.reads.locale);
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
            slide: p.part((b, index: number) => b.attrs({ role: 'group', 'aria-roledescription': messages.slide, 'aria-label': LocaleProvider.text(p.reads.locale).position({ position: index + 1, count }), [slide]: '', inert: index === model.current ? undefined : '' })),
            status: p.part((b) => b.attr('role', 'status').children(LocaleProvider.text(p.reads.locale).position({ position: model.current + 1, count }))),
            previous: step(messages.previous, -1),
            next: step(messages.next, 1),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carousel };
