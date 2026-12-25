import { translate } from '@rasm/format/translate';
import { TransitionPattern } from '@rasm/web-motion/transition-pattern';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Icon } from '@rasm/web-ui/display/icon';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Array, Number, Record, Schema } from 'effect';
import { Component, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard } from 'effect/ui/html';
import { DirectionProvider } from 'effect/ui/kit';
import { ArrowUpRight, ChevronLeft, ChevronRight, Maximize, Minus, Plus } from 'lucide';
import { Alt } from '#/view/alt';
import { Picture } from '#/view/picture';

// --- [VALUES] --------------------------------------------------------------------------

const zoom = Viewport.Options.make({ step: Math.exp(0.3), bounds: { minimum: 1, maximum: 4 }, keys: true });

const filmstripLayout = FocusStrip.Layout.make({ heroWidth: 72, neighborScale: 0.85, heroGap: 8, outerGap: 6, mode: 'center-locked', slots: 7 });

const arrows = { ltr: { ArrowLeft: -1, ArrowRight: 1 }, rtl: { ArrowLeft: 1, ArrowRight: -1 } } as const satisfies Record<'ltr' | 'rtl', Record<'ArrowLeft' | 'ArrowRight', 1 | -1>>;

const messages = translate(
    'en',
    { fit: 'Fit to screen', previous: 'Previous image', next: 'Next image', original: 'Open original', filmstrip: 'Filmstrip' },
    { fa: { fit: 'اندازهٔ صفحه', previous: 'تصویر قبلی', next: 'تصویر بعدی', original: 'باز کردن نسخهٔ اصلی', filmstrip: 'نوار تصاویر' }, ar: { fit: 'ملاءمة الشاشة', previous: 'الصورة السابقة', next: 'الصورة التالية', original: 'فتح الأصل', filmstrip: 'شريط الصور' } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const changes = { Closed: {}, Moved: { index: Schema.Int } };

const Events = UiSchema.TaggedEnum(changes);

const Message = UiSchema.TaggedEnum({ ...changes, Hidden: {} });

const Filmstrip = FocusStrip.of(Picture.Still);

const Stage = Html.ref('MediaLightboxStage', 'div');

// --- [OPERATIONS] ----------------------------------------------------------------------

const Lightbox = Html.component({
    name: 'MediaLightbox',
    props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still), index: Schema.Int, open: Schema.Boolean, label: Schema.NonEmptyString }),
    model: Schema.Null,
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true }, direction: { provider: DirectionProvider, optional: true } },
}).make({
    init: () => null,
    update: {
        Closed: ($, event) => $.emit(event),
        Moved: ($, event) =>
            $.emit(event)
                .viewTransition(TransitionPattern.types($.props.index, event.index))
                .run(HtmlCommand.focus(Stage, () => Component.noop)),
        Hidden: ($) => $.viewTransition(),
    },
    view: (h) => {
        const { items, index, open, label } = h.props;
        const text = messages(h.reads.locale);
        const builtin = LocaleProvider.text(h.reads.locale);
        const target = (by: number) => Number.clamp(index + by, { minimum: 0, maximum: items.length - 1 });
        const current = Array.getUnsafe(items, target(0));
        const step = (by: 1 | -1, name: string, icon: typeof ChevronLeft) =>
            h.button
                .attrs({ type: 'button', 'aria-label': name, 'data-media-lightbox-step': '' })
                .disabled(target(by) === index)
                .on('click', Message.Moved({ index: target(by) }))
                .children(Icon(h, { key: name, props: { icon, directional: true } }));
        return OverlayDialog(h, {
            key: 'dialog',
            props: { open, title: label, presentation: 'fullscreen' },
            onEmit: { RequestedClose: () => Message.Closed(), Settled: ({ open: shown }) => (shown ? undefined : Message.Hidden()) },
            slots: {
                body: Viewport(h, {
                    key: `viewport-${index}`,
                    props: zoom,
                    view: (viewport) => {
                        const slideKeys = (allowArrows: boolean) =>
                            HtmlKeyboard.shortcuts(
                                [...(allowArrows ? Record.collect(arrows[h.reads.direction?.direction ?? 'ltr'], (key, by) => ({ key, at: target(by) })) : []), { key: 'Home', at: 0 }, { key: 'End', at: items.length - 1 }].flatMap(({ key, at }) => (at === index ? [] : [{ key, message: Message.Moved({ index: at }) }])),
                            );
                        const keys = slideKeys(viewport.scale <= zoom.bounds.minimum);
                        const filmstripKeys = slideKeys(true);
                        return h.div
                            .attrs({ 'data-media-lightbox': '' })
                            .on('keydown', keys, { preventDefault: true })
                            .children(
                                viewport
                                    .frame(h.div.ref(Stage).attrs({ 'data-media-lightbox-stage': '' }))
                                    .on('keydown', keys, { preventDefault: true })
                                    .style(TransitionPattern.style('shared-axis', `media-lightbox-${h.id('stage')}`))
                                    .children(viewport.surface(h.div).children(Picture(h, { key: `picture-${index}`, props: { ...current, sizes: `${zoom.bounds.maximum * 100}vw`, priority: 'visible' } }))),
                                items.length > 1
                                    ? Filmstrip(h, {
                                          key: 'filmstrip',
                                          props: {
                                              items: items.map((still, at) => ({ id: `${at}`, value: still, label: Alt.match(still.alt, { Decorative: () => builtin.position({ position: at + 1, count: items.length }), Described: ({ text: altText }) => altText }) })),
                                              activeId: `${index}`,
                                              label: text.filmstrip,
                                              layout: filmstripLayout,
                                              wrap: false,
                                          },
                                          onEmit: { Activated: ({ index: at }) => (at === index ? undefined : Message.Moved({ index: at })), SelectionChanged: () => undefined, WindowChanged: () => undefined },
                                          view: (strip) =>
                                              strip
                                                  .root(h.div.attr('data-media-lightbox-filmstrip', '').style({ '--hero-width': `${filmstripLayout.heroWidth}px` }))
                                                  .on('keydown', filmstripKeys, { preventDefault: true })
                                                  .children(
                                                      strip.items.map((entry) =>
                                                          strip.item(h.div.key(entry.id).attr('data-media-lightbox-thumb', ''), entry).children(Picture(h, { key: `thumb-${entry.id}`, props: { ...entry.value, alt: Alt.cases.Decorative.make({}), sizes: `${filmstripLayout.heroWidth}px`, priority: 'deferred' } })),
                                                      ),
                                                  ),
                                      })
                                    : undefined,
                                h.div.attrs({ 'data-media-lightbox-controls': '' }).children(
                                    items.length > 1 ? [step(-1, text.previous, ChevronLeft), h.span.attr('role', 'status').children(builtin.position({ position: index + 1, count: items.length })), step(1, text.next, ChevronRight)] : undefined,
                                    viewport.toolbar(h.div).children(
                                        viewport
                                            .zoomOut(h.button)
                                            .attr('aria-label', viewport.labels.zoomOut)
                                            .children(Icon(h, { key: 'zoom-out', props: { icon: Minus } })),
                                        viewport
                                            .reset(h.button)
                                            .attr('aria-label', text.fit)
                                            .children(Icon(h, { key: 'fit', props: { icon: Maximize } })),
                                        viewport
                                            .zoomIn(h.button)
                                            .attr('aria-label', viewport.labels.zoomIn)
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
