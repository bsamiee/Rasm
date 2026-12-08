import { Icon } from '@rasm/web-ui/display/icon';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Messages } from '@rasm/web-ui/messages';
import { Dialog } from '@rasm/web-ui/overlay/dialog';
import { Array, Match, Number, Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { ArrowUpRight, ChevronLeft, ChevronRight, Maximize, Minus, Plus } from 'lucide';
import { Picture } from '#/view/picture';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

const zoom = Viewport.Options.make({ step: Math.exp(0.3), wheel: 0.01, bounds: { minimum: 1, maximum: 4 }, keys: true });

const arrows = {
    ltr: { ArrowLeft: -1, ArrowRight: 1 },
    rtl: { ArrowLeft: 1, ArrowRight: -1 },
} as const satisfies Record<'ltr' | 'rtl', Record<'ArrowLeft' | 'ArrowRight', 1 | -1>>;

const messages = Messages.make(
    'en',
    { zoom: 'Zoom', zoomIn: 'Zoom in', zoomOut: 'Zoom out', fit: 'Fit to screen', previous: 'Previous image', next: 'Next image', original: 'Open original' },
    {
        fa: { zoom: 'بزرگ‌نمایی', zoomIn: 'بزرگ‌نمایی بیشتر', zoomOut: 'کوچک‌نمایی', fit: 'اندازهٔ صفحه', previous: 'تصویر قبلی', next: 'تصویر بعدی', original: 'باز کردن نسخهٔ اصلی' },
        ar: { zoom: 'التكبير', zoomIn: 'تكبير', zoomOut: 'تصغير', fit: 'ملاءمة الشاشة', previous: 'الصورة السابقة', next: 'الصورة التالية', original: 'فتح الأصل' },
    },
);

// --- [MODELS] --------------------------------------------------------------------------

const Transition = Schema.Literals(['lightbox-open', 'lightbox-close', 'lightbox-next', 'lightbox-previous']);

const changes = { Closed: {}, Moved: { index: Schema.Int } };

const Events = UiSchema.TaggedEnum(changes);

const Message = UiSchema.TaggedEnum({ ...changes, Transitioned: { transition: Transition } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Lightbox = Html.component({
    name: 'MediaLightbox',
    props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still), index: Schema.Int, open: Schema.Boolean, label: Schema.NonEmptyString }),
    model: Schema.Null,
    message: Message,
    events: Events,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => null,
    onPropsChange: (props, previous) =>
        Match.value({ toggled: props.open !== previous.open, open: props.open, step: Math.sign(props.index - previous.index) }).pipe(
            Match.when({ toggled: true, open: true }, () => Message.Transitioned({ transition: 'lightbox-open' })),
            Match.when({ toggled: true }, () => Message.Transitioned({ transition: 'lightbox-close' })),
            Match.when({ open: true, step: 1 }, () => Message.Transitioned({ transition: 'lightbox-next' })),
            Match.when({ open: true, step: -1 }, () => Message.Transitioned({ transition: 'lightbox-previous' })),
            Match.orElse(() => undefined),
        ),
    update: {
        Closed: ($) => $.set($.model).emit(Events.Closed()),
        Moved: ($, { index }) => $.set($.model).emit(Events.Moved({ index })),
        Transitioned: ($, { transition }) => $.set($.model).viewTransition([transition]),
    },
    view: (h) => {
        const { items, index, open, label } = h.props;
        const locale = h.reads.locale ?? undetermined;
        const text = messages(locale);
        const { position } = Messages.builtin(locale);
        const target = (by: number) => Number.clamp(index + by, { minimum: 0, maximum: items.length - 1 });
        const current = Array.getUnsafe(items, target(0));
        const step = (by: 1 | -1, name: string, icon: typeof ChevronLeft) =>
            h.button
                .attrs({ type: 'button', 'aria-label': name, 'data-media-lightbox-step': '' })
                .disabled(target(by) === index)
                .on('click', Message.Moved({ index: target(by) }))
                .children(Icon(h, { key: name, props: { icon } }));
        return Dialog(h, {
            key: 'dialog',
            props: { open, title: label },
            onEmit: { RequestedClose: () => Message.Closed(), Settled: () => undefined },
            slots: {
                body: Viewport(h, {
                    key: `viewport-${index}`,
                    props: zoom,
                    view: (viewport) =>
                        h.div
                            .attrs({ 'data-media-lightbox': '' })
                            .on(
                                'keydown',
                                HtmlKeyboard.shortcuts(
                                    [...(viewport.scale > zoom.bounds.minimum ? [] : Record.collect(arrows[locale.getTextInfo().direction ?? 'ltr'], (key, by) => ({ key, at: target(by) }))), { key: 'Home', at: 0 }, { key: 'End', at: items.length - 1 }]
                                        .filter(({ at }) => at !== index)
                                        .map(({ key, at }) => ({ key, message: Message.Moved({ index: at }) })),
                                ),
                                { preventDefault: true },
                            )
                            .children(
                                viewport
                                    .frame(h.div.attrs({ 'data-media-lightbox-stage': '' }))
                                    .style({ viewTransitionName: `media-lightbox-${h.id('stage')}`, viewTransitionClass: 'media-lightbox' })
                                    .children(viewport.surface(h.div).children(Picture(h, { key: `picture-${index}`, props: { ...current, sizes: `${zoom.bounds.maximum * 100}vw`, priority: 'visible' } }))),
                                h.div.attrs({ 'data-media-lightbox-controls': '' }).children(
                                    items.length > 1 ? [step(-1, text.previous, ChevronLeft), h.span.attr('role', 'status').children(position({ position: index + 1, count: items.length })), step(1, text.next, ChevronRight)] : undefined,
                                    h.div.attrs({ role: 'group', 'aria-label': text.zoom }).children(
                                        viewport
                                            .zoomOut(h.button)
                                            .attr('aria-label', text.zoomOut)
                                            .children(Icon(h, { key: 'zoom-out', props: { icon: Minus } })),
                                        viewport
                                            .reset(h.button)
                                            .attr('aria-label', text.fit)
                                            .children(Icon(h, { key: 'fit', props: { icon: Maximize } })),
                                        viewport
                                            .zoomIn(h.button)
                                            .attr('aria-label', text.zoomIn)
                                            .children(Icon(h, { key: 'zoom-in', props: { icon: Plus } })),
                                    ),
                                    h.a.attrs({ href: current.src, rel: 'noreferrer', target: '_blank' }).children(text.original, Icon(h, { key: 'original', props: { icon: ArrowUpRight } })),
                                ),
                            ),
                }),
            },
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lightbox };
