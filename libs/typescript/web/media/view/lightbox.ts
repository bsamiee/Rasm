import { Icon } from '@rasm/web-ui/display/icon';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { Messages } from '@rasm/web-ui/messages';
import { Dialog } from '@rasm/web-ui/overlay/dialog';
import { Array, Number, Record, Schema } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard } from 'effect/ui/html';
import { ArrowUpRight, ChevronLeft, ChevronRight, Maximize, Minus, Plus } from 'lucide';
import { Picture } from '#/view/picture';

// --- [CONSTANTS] -----------------------------------------------------------------------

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

const changes = { Closed: {}, Moved: { index: Schema.Int } };

const Events = UiSchema.TaggedEnum(changes);

const Message = UiSchema.TaggedEnum({ ...changes, Hidden: {} });

// --- [SERVICES] ------------------------------------------------------------------------

const Stage = Html.ref('MediaLightboxStage', 'div');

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
    update: {
        Closed: ($, event) => $.emit(event),
        Moved: ($, event) =>
            $.emit(event)
                .viewTransition([event.index > $.props.index ? 'lightbox-next' : 'lightbox-previous'])
                .run(HtmlCommand.focus(Stage, () => Component.noop)),
        Hidden: ($) => $.viewTransition(),
    },
    view: (h) => {
        const { items, index, open, label } = h.props;
        const text = messages(h.reads.locale);
        const { position } = Messages.builtin(h.reads.locale);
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
            onEmit: { RequestedClose: () => Message.Closed(), Settled: ({ open: shown }) => (shown ? undefined : Message.Hidden()) },
            slots: {
                body: Viewport(h, {
                    key: `viewport-${index}`,
                    props: zoom,
                    view: (viewport) => {
                        const keys = HtmlKeyboard.shortcuts(
                            [...(viewport.scale > zoom.bounds.minimum ? [] : Record.collect(arrows[h.reads.locale?.getTextInfo().direction ?? 'ltr'], (key, by) => ({ key, at: target(by) }))), { key: 'Home', at: 0 }, { key: 'End', at: items.length - 1 }]
                                .filter(({ at }) => at !== index)
                                .map(({ key, at }) => ({ key, message: Message.Moved({ index: at }) })),
                        );
                        return h.div
                            .attrs({ 'data-media-lightbox': '' })
                            .on('keydown', keys, { preventDefault: true })
                            .children(
                                viewport
                                    .frame(h.div.ref(Stage).attrs({ 'data-media-lightbox-stage': '' }))
                                    .style({ viewTransitionName: `media-lightbox-${h.id('stage')}`, viewTransitionClass: 'media-lightbox' })
                                    .on('keydown', keys, { preventDefault: true })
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
                            );
                    },
                }),
            },
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lightbox };
