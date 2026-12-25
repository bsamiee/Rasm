import { translate } from '@rasm/intl/translate';
import { Array, Effect, Equal, MutableRef, Number, Option, Order, Queue, Schema, Stream } from 'effect';
import { Mount, UiSchema, type View } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { ArrowLeft, ArrowRight } from 'lucide';
import { decorate } from '#/decorate';
import { Icon } from '#/display/icon';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const slideId = 'data-slide';

const texts = translate(
    'en',
    { carousel: 'carousel', slide: 'slide', slides: 'Slides', previous: 'Previous slide', next: 'Next slide' },
    { ar: { carousel: 'عرض شرائح', slide: 'شريحة', slides: 'الشرائح', previous: 'الشريحة السابقة', next: 'الشريحة التالية' }, fa: { carousel: 'نمایش اسلاید', slide: 'اسلاید', slides: 'اسلایدها', previous: 'اسلاید قبلی', next: 'اسلاید بعدی' } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Scrolled: { id: Schema.String }, Requested: { id: Schema.String } });

const Events = UiSchema.TaggedEnum({ ChangedCurrent: { id: Schema.String } });

interface Carousel<Msg, R = never> {
    readonly key?: string | undefined;
    readonly label: string;
    readonly slides: Array.NonEmptyReadonlyArray<{ readonly id: string; readonly label?: string | undefined; readonly children: View.Input<Msg, R> }>;
    readonly current?: string | undefined;
    readonly onCurrent?: ((id: string) => Msg) | undefined;
    readonly slidesPerView?: number | undefined;
    readonly dots?: boolean | undefined;
    readonly wrap?: boolean | undefined;
    readonly leading?: View.Input<Msg, R>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureOffset = (node: HTMLElement, slide: Element): number => {
    const isMirrored = node.matches(':dir(rtl)');
    const edge = isMirrored ? 'right' : 'left';
    const direction = isMirrored ? -1 : 1;
    const distance = (slide.getBoundingClientRect()[edge] - node.getBoundingClientRect()[edge]) * direction;
    const offset = Math.min(distance, node.scrollWidth - node.clientWidth - Math.abs(node.scrollLeft));
    return Math.abs(offset) < 1 ? 0 : offset * direction;
};

const findNearestId = (node: HTMLElement): Option.Option<string> =>
    Array.match(Array.fromIterable(node.querySelectorAll(`[${slideId}]`)), {
        onEmpty: Option.none,
        onNonEmpty: (slides) =>
            Option.fromNullOr(
                Array.min(
                    slides,
                    Order.mapInput(Order.Number, (slide: Element) => Math.abs(measureOffset(node, slide))),
                ).getAttribute(slideId),
            ),
    });

const Track = Mount.makeStream('CarouselTrack', { args: { current: Schema.String, ids: Schema.Array(Schema.String) } }, (node: HTMLElement, initial, changes) =>
    Stream.callback<typeof Message.Type>(
        Effect.fnUntraced(function* (queue) {
            const signal = yield* Effect.abortSignal;
            const latestIds = MutableRef.make(initial.ids);
            const requestedId = MutableRef.make(Option.none<string>());
            const scrollToSlide = (id: string, behavior: ScrollBehavior): boolean => {
                const offset = Option.match(Option.fromNullOr(node.querySelector(`[${slideId}="${CSS.escape(id)}"]`)), { onNone: () => 0, onSome: (slide) => measureOffset(node, slide) });
                node.scrollTo({ left: node.scrollLeft + offset, behavior });
                return offset !== 0;
            };
            scrollToSlide(initial.current, 'instant');
            (['pointerdown', 'wheel', 'keydown'] as const).forEach((type) => {
                node.addEventListener(
                    type,
                    () => {
                        MutableRef.set(requestedId, Option.none());
                    },
                    { passive: true, signal },
                );
            });
            node.addEventListener(
                'scrollend',
                () => {
                    const isInterrupted = Option.exists(MutableRef.getAndSet(requestedId, Option.none()), (id) => scrollToSlide(id, 'instant'));
                    Option.map(isInterrupted ? Option.none() : findNearestId(node), (id) => Queue.offerUnsafe(queue, Message.Scrolled({ id })));
                },
                { signal },
            );
            yield* changes.pipe(
                Stream.drop(1),
                Stream.runForEach(({ current, ids }) =>
                    Effect.sync(() => {
                        const hasSameSlides = Equal.equals(MutableRef.getAndSet(latestIds, ids), ids);
                        MutableRef.set(requestedId, scrollToSlide(current, hasSameSlides ? 'auto' : 'instant') ? Option.some(current) : Option.none());
                    }),
                ),
                Effect.forkScoped({ startImmediately: true }),
            );
        }),
    ),
);

const CarouselState = Html.component({
    name: 'Carousel',
    props: Schema.Struct({ ids: Schema.NonEmptyArray(Schema.String), current: Schema.optional(Schema.String), slidesPerView: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(1)), wrap: Schema.Boolean }),
    model: Schema.Struct({ currentId: Schema.String, visibleId: Schema.String }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: ({ props: { ids, current = ids[0] } }) => ({ currentId: current, visibleId: current }),
    update: { Scrolled: ($, { id }) => $.set({ currentId: id, visibleId: id }).emit(...(id === ($.props.current ?? $.model.currentId) ? [] : [Events.ChangedCurrent({ id })])), Requested: ($, { id }) => $.evolve({ currentId: id }).emit(Events.ChangedCurrent({ id })) },
    parts: (p, { currentId, visibleId }) => {
        const { ids, current = currentId, slidesPerView, wrap } = p.props;
        const { carousel, slide, slides, previous, next } = texts(p.reads.locale);
        const { position } = LocaleProvider.text(p.reads.locale);
        const pageSize = Math.floor(slidesPerView);
        const pages = Array.dedupe(Array.makeBy(Math.ceil(ids.length / pageSize), (page) => Number.clamp(page * pageSize, { minimum: 0, maximum: Math.max(0, ids.length - pageSize) })));
        const findPage = (id: string) =>
            Math.max(
                0,
                pages.findIndex((firstIndex) => firstIndex >= ids.indexOf(id)),
            );
        const currentPage = findPage(current);
        const firstVisibleIndex = Math.max(0, ids.indexOf(visibleId));
        const requestPage = (page: number) => {
            const id = ids[pages[wrap ? (page + pages.length) % pages.length : page] ?? ids.length];
            return id === undefined || id === current ? undefined : Message.Requested({ id });
        };
        const makeStepper = (label: string, step: 1 | -1) => p.part('button', (b) => b.attrs({ type: 'button', 'aria-label': label, 'aria-controls': p.id('slides'), 'aria-disabled': requestPage(currentPage + step) === undefined ? 'true' : undefined }).on('click', () => requestPage(currentPage + step)));
        return {
            pages: Array.makeBy(pages.length, (page) => page),
            root: p.part((b) => b.attr('aria-roledescription', carousel)),
            slides: p.part('div', (b) => b.attrs({ id: p.id('slides'), role: 'group', tabindex: '0', 'aria-label': slides }).onMount(Track({ current, ids }))),
            slide: p.part((b, id: string, label: string | undefined) => {
                const index = ids.indexOf(id);
                const isVisible = index >= firstVisibleIndex && index < firstVisibleIndex + Math.ceil(slidesPerView);
                return b.attrs({ role: 'group', 'aria-roledescription': slide, 'aria-label': label ?? position({ position: index + 1, count: ids.length }), [slideId]: id, inert: isVisible ? undefined : '' });
            }),
            status: p.part((b) => b.attr('role', 'status').children(position({ position: findPage(visibleId) + 1, count: pages.length }))),
            previous: makeStepper(previous, -1),
            next: makeStepper(next, 1),
            dot: p.part('button', (b, page: number) => b.attrs({ type: 'button', 'aria-label': position({ position: page + 1, count: pages.length }), 'aria-controls': p.id('slides'), 'aria-current': page === currentPage ? 'true' : undefined }).on('click', () => requestPage(page))),
        };
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Carousel = <Msg, R = never>(h: Html.H<Msg>, { key, label, slides, current, onCurrent, slidesPerView = 1, dots = false, wrap = false, leading }: Carousel<Msg, R>) =>
    CarouselState(h, {
        ...(key !== undefined && { key }),
        props: { ids: Array.map(slides, ({ id }) => id), current, slidesPerView, wrap },
        onEmit: { ChangedCurrent: ({ id }) => onCurrent?.(id) },
        view: (carousel) =>
            carousel
                .root(h.section)
                .attrs({ class: 'part-carousel', 'aria-label': label })
                .children(
                    carousel.pages.length === 1
                        ? leading
                        : h.div
                              .key('controls')
                              .class('part-carousel-controls')
                              .children(
                                  leading,
                                  carousel.previous(decorate(h.button.key('previous'), 'button', { variant: 'ghost', shape: 'square' })).children(Icon(h, ArrowLeft, { directional: true })),
                                  dots
                                      ? h.div
                                            .key('dots')
                                            .class('part-dots')
                                            .children(carousel.pages.map((page) => carousel.dot(h.button.key(`${page}`), page).class('part-dot')))
                                      : undefined,
                                  carousel.next(decorate(h.button.key('next'), 'button', { variant: 'ghost', shape: 'square' })).children(Icon(h, ArrowRight, { directional: true })),
                                  carousel.status(h.span.key('status').attr('data-visually-hidden', '')),
                              ),
                    carousel
                        .slides(h.div.key('slides'))
                        .class('part-slides')
                        .style({ '--slides-per-view': `${slidesPerView}` })
                        .children(slides.map((slide) => carousel.slide(h.div.key(slide.id), slide.id, slide.label).class('part-slide').children(slide.children))),
                ),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carousel };
