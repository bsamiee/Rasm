import { translate } from '@rasm/intl/translate';
import { TransitionPattern } from '@rasm/web-motion/transition-pattern';
import { FocusStrip } from '@rasm/web-ui/collection/focus-strip';
import { Icon } from '@rasm/web-ui/display/icon';
import { Viewport } from '@rasm/web-ui/interaction/viewport';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDialog } from '@rasm/web-ui/overlay/dialog';
import { Array, Number, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Command, Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard } from 'effect/ui/html';
import { Button, DirectionProvider, Swipe } from 'effect/ui/kit';
import { ArrowUpRight, ChevronLeft, ChevronRight, Maximize, Minus, Plus } from 'lucide';
import { Alt } from '#/view/alt';
import { Picture } from '#/view/picture';

// --- [VALUES] --------------------------------------------------------------------------

const zoom = Viewport.Options.make({ step: Math.exp(0.3), bounds: { minimum: 1, maximum: 4 }, keys: true });

const filmstripLayout = FocusStrip.Layout.make({ heroWidth: 72, neighborScale: 0.85, heroGap: 8, outerGap: 6, mode: 'center-locked', slots: 7 });

const localization = translate(
    'en',
    { fit: 'Fit to screen', previous: 'Previous image', next: 'Next image', original: 'Open original', filmstrip: 'Filmstrip' },
    { fa: { fit: 'اندازهٔ صفحه', previous: 'تصویر قبلی', next: 'تصویر بعدی', original: 'باز کردن نسخهٔ اصلی', filmstrip: 'نوار تصاویر' }, ar: { fit: 'ملاءمة الشاشة', previous: 'الصورة السابقة', next: 'الصورة التالية', original: 'فتح الأصل', filmstrip: 'شريط الصور' } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ Closed: {}, Moved: { index: Schema.Int } });

const Message = UiSchema.TaggedEnum({ Closed: {}, Moved: { index: Schema.Int, by: Schema.optional(Schema.Literals([-1, 1])) }, Retried: {} });

const Filmstrip = FocusStrip.of(Picture.Still);

const Frame = Html.ref('LightboxFrame', 'div');

const Step = Html.ref('LightboxStep', 'button');

// --- [OPERATIONS] ----------------------------------------------------------------------

const Lightbox = Html.component({
    name: 'Lightbox',
    props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still), index: Schema.Int, open: Schema.Boolean, label: Schema.NonEmptyString, popupId: Schema.optional(Schema.NonEmptyString) }),
    model: Schema.Struct({ pattern: TransitionPattern, retries: Schema.Record(Schema.String, Schema.Int) }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true }, direction: { provider: DirectionProvider, optional: true } },
}).make({
    init: () => ({ pattern: 'container-transform', retries: {} }),
    update: {
        Closed: ($, event) => $.evolve({ pattern: 'container-transform' }).emit(event).viewTransition(),
        Moved: ($, { index, by }) =>
            $.evolve({ pattern: 'shared-axis' })
                .emit(Events.Moved({ index }))
                .viewTransition(TransitionPattern.types($.props.index, index))
                .run(HtmlCommand.Focus.make({ ref: by === undefined ? Frame : Step.at(by) }).pipe(Command.asNoop)),
        Retried: ($) => $.evolve({ retries: { ...$.model.retries, [$.props.index]: ($.model.retries[$.props.index] ?? 0) + 1 } }),
    },
    view: (h, { pattern, retries }) => {
        const { items, index, open, label, popupId = h.id('popup') } = h.props;
        const text = localization(h.reads.locale);
        const builtin = LocaleProvider.text(h.reads.locale);
        const target = (by: number) => Number.clamp(index + by, { minimum: 0, maximum: items.length - 1 });
        const current = Array.getUnsafe(items, target(0));
        const forward = h.reads.direction?.direction === 'rtl' ? -1 : 1;
        const ends = { Home: 0, End: items.length - 1 };
        const swipes = { up: undefined, down: undefined, left: target(forward), right: target(-forward) };
        const turns = (keys: Record.ReadonlyRecord<string, number>) =>
            HtmlKeyboard.shortcuts(
                Record.collect(
                    Record.filter(keys, (at) => at !== index),
                    (key, at) => ({ key, message: Message.Moved({ index: at }) }),
                ),
            );
        const arrowKeys = turns({ ...ends, ArrowLeft: swipes.right, ArrowRight: swipes.left });
        const step = (by: 1 | -1, name: string, icon: typeof ChevronLeft) =>
            Button(h, { element: h.button.key(name).ref(Step.at(by)).attrs({ 'aria-label': name, part: by < 0 ? 'previous Lightbox-previous' : 'next Lightbox-next' }), props: { disabled: target(by) === index, focusableWhenDisabled: true }, onPress: Message.Moved({ by, index: target(by) }) }).children(
                Icon(h, icon, { directional: true }),
            );
        return OverlayDialog(h, {
            key: 'dialog',
            props: { open, id: popupId, title: label, presentation: 'fullscreen' },
            onEmit: { RequestedClose: () => Message.Closed(), Settled: () => undefined },
            slots: {
                body: Viewport(h, {
                    key: `viewport-${index}`,
                    props: zoom,
                    view: (viewport) => {
                        const zoomed = viewport.scale > zoom.bounds.minimum;
                        const keys = zoomed ? turns(ends) : arrowKeys;
                        return h.div
                            .attrs({ part: 'root Lightbox-root' })
                            .on('keydown', keys, { preventDefault: true })
                            .children(
                                h.div
                                    .attr('part', 'slide Lightbox-slide')
                                    .on('dragstart', () => undefined, { preventDefault: 'always' })
                                    .onMount(
                                        Swipe.TrackSwipe({ directions: zoomed ? [] : Struct.keys(swipes).filter((direction) => swipes[direction] !== index) }).pipe(
                                            Mount.map((event) => (event._tag === 'Dismissed' ? UndefinedOr.match(swipes[event.direction], { onUndefined: () => Message.Closed(), onDefined: (at) => Message.Moved({ index: at }) }) : Component.noop)),
                                        ),
                                    )
                                    .children(
                                        viewport
                                            .frame(h.div.ref(Frame).attrs({ part: 'viewport Lightbox-viewport' }))
                                            .on('keydown', keys, { preventDefault: true })
                                            .style(open ? TransitionPattern.style(pattern, `media-${popupId}`) : {})
                                            .children(viewport.surface(h.div).children(Picture(h, { key: `picture-${index}`, props: { ...current, sizes: `${Math.ceil(viewport.scale * 100)}vw`, priority: 'visible' }, onEmit: ({ _tag }) => (_tag === 'Reloaded' ? Message.Retried() : undefined) }))),
                                    ),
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
                                                  .root(h.div.attr('part', 'filmstrip Lightbox-filmstrip').style({ '--hero-width': `${filmstripLayout.heroWidth}px` }))
                                                  .on('keydown', arrowKeys, { preventDefault: true })
                                                  .children(
                                                      strip.items.map((entry) =>
                                                          strip
                                                              .item(h.div.key(entry.id).attr('part', 'thumbnail Lightbox-thumbnail'), entry)
                                                              .children(Picture(h, { key: `thumb-${entry.id}-${retries[entry.id] ?? 0}`, props: { ...entry.value, alt: Alt.cases.Decorative.make({}), sizes: `${filmstripLayout.heroWidth}px`, priority: 'deferred', failure: 'icon' } })),
                                                      ),
                                                  ),
                                      })
                                    : undefined,
                                h.div
                                    .attrs({ part: 'controls Lightbox-controls' })
                                    .children(
                                        items.length > 1 ? [step(-1, text.previous, ChevronLeft), h.span.attr('role', 'status').children(builtin.position({ position: index + 1, count: items.length })), step(1, text.next, ChevronRight)] : undefined,
                                        viewport
                                            .toolbar(h.div)
                                            .children(
                                                viewport.zoomOut(h.button).attr('aria-label', viewport.labels.zoomOut).children(Icon(h, Minus)),
                                                viewport.reset(h.button).attr('aria-label', text.fit).children(Icon(h, Maximize)),
                                                viewport.zoomIn(h.button).attr('aria-label', viewport.labels.zoomIn).children(Icon(h, Plus)),
                                            ),
                                        h.a.attrs({ href: current.src, rel: 'noreferrer', target: '_blank' }).children(text.original, Icon(h, ArrowUpRight)),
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
