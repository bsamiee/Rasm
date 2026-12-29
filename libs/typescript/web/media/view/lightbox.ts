import { translate } from '@rasm/intl/translate';
import { Box } from '@rasm/vector/primitives/box';
import { TransitionPattern } from '@rasm/web-motion/transition-pattern';
import { Collection } from '@rasm/web-ui/collection';
import { CollectionHero } from '@rasm/web-ui/collections/hero';
import { Icon } from '@rasm/web-ui/display/icon';
import { Localized } from '@rasm/web-ui/localized';
import { OverlayDialog } from '@rasm/web-ui/overlays/dialog';
import { PanZoomArea } from '@rasm/web-ui/pan-zoom/area';
import { Array, Number, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Command, Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand, HtmlKeyboard } from 'effect/ui/html';
import { Button, DirectionProvider, Swipe } from 'effect/ui/kit';
import { ArrowUpRight, ChevronLeft, ChevronRight, Maximize, Minus, Plus } from 'lucide';
import { Alt } from '#/view/alt';
import { Picture } from '#/view/picture';

// --- [VALUES] --------------------------------------------------------------------------

const localization = translate(
    'en',
    { zoom: 'Zoom', previous: 'Previous image', next: 'Next image', original: 'Open original', filmstrip: 'Filmstrip' },
    { fa: { zoom: 'بزرگ‌نمایی', previous: 'تصویر قبلی', next: 'تصویر بعدی', original: 'باز کردن نسخهٔ اصلی', filmstrip: 'نوار تصاویر' }, ar: { zoom: 'التكبير والتصغير', previous: 'الصورة السابقة', next: 'الصورة التالية', original: 'فتح الأصل', filmstrip: 'شريط الصور' } },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ Closed: {}, Moved: { index: Schema.Int } });

const Message = UiSchema.TaggedEnum({ Closed: {}, Moved: { index: Schema.Int, delta: Schema.optional(Schema.Literals([-1, 1])) }, Retried: {} });

const Filmstrip = Collection.of(Schema.Struct({ id: Schema.String, title: Schema.String, index: Schema.Int, still: Picture.Still }), { key: 'id', title: 'title' });

const Frame = Html.ref('LightboxFrame', 'div');

const Step = Html.ref('LightboxStep', 'button');

// --- [OPERATIONS] ----------------------------------------------------------------------

const Lightbox = Html.component({
    name: 'Lightbox',
    props: Schema.Struct({
        items: Schema.NonEmptyArray(Picture.Still),
        index: Schema.Int,
        open: Schema.Boolean,
        label: Schema.NonEmptyString,
        popupId: Schema.optional(Schema.NonEmptyString),
        doubleClick: PanZoomArea.Options.fields.doubleClick,
        thumbnailWidth: Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThan(0))),
    }),
    model: Schema.Struct({ pattern: TransitionPattern, retries: Schema.Record(Schema.String, Schema.Int) }),
    message: Message,
    events: Events,
    reads: { ...Localized.reads, direction: { provider: DirectionProvider, optional: true } },
}).make({
    init: () => ({ pattern: 'container-transform', retries: {} }),
    update: {
        Closed: ($, event) => $.evolve({ pattern: 'container-transform' }).emit(event).viewTransition(),
        Moved: ($, { index, delta }) => {
            const focus = HtmlCommand.Focus.make({ ref: delta === undefined ? Frame : Step.at(delta) }).pipe(Command.asNoop);
            return index === $.props.index ? $.evolve({}).run(focus) : $.evolve({ pattern: 'shared-axis' }).emit(Events.Moved({ index })).viewTransition(TransitionPattern.types($.props.index, index)).run(focus);
        },
        Retried: ($) => $.evolve({ retries: { ...$.model.retries, [$.props.index]: ($.model.retries[$.props.index] ?? 0) + 1 } }),
    },
    view: (h, { pattern, retries }) => {
        const { items, index, open, label, popupId = h.id('popup'), doubleClick = { scale: 2.5, tolerance: 1.05 }, thumbnailWidth = 72 } = h.props;
        const text = localization(h.reads.locale);
        const builtin = Localized.text(h.reads.locale);
        const ends = { Home: 0, End: items.length - 1 };
        const getTargetIndex = (delta: number) => Number.clamp(index + delta, { minimum: ends.Home, maximum: ends.End });
        const current = Array.getUnsafe(items, getTargetIndex(0));
        const forward = h.reads.direction?.direction === 'rtl' ? -1 : 1;
        const swipes = { up: undefined, down: undefined, left: getTargetIndex(forward), right: getTargetIndex(-forward) };
        const createPageShortcuts = (keys: Record.ReadonlyRecord<string, number>) =>
            HtmlKeyboard.shortcuts(
                Record.collect(
                    Record.filter(keys, (targetIndex) => targetIndex !== index),
                    (key, targetIndex) => ({ key, message: Message.Moved({ index: targetIndex }) }),
                ),
            );
        const arrowKeys = createPageShortcuts({ ...ends, ArrowLeft: swipes.right, ArrowRight: swipes.left });
        const renderStepButton = (delta: 1 | -1, name: string, icon: typeof ChevronLeft) =>
            Button(h, {
                element: h.button
                    .key(name)
                    .ref(Step.at(delta))
                    .attrs({ 'aria-label': name, class: delta < 0 ? 'part-previous part-Lightbox-previous' : 'part-next part-Lightbox-next' }),
                props: { disabled: getTargetIndex(delta) === index, focusableWhenDisabled: true },
                onPress: Message.Moved({ delta, index: getTargetIndex(delta) }),
            }).children(Icon(h, icon, { directional: true }));
        const { width, height } = current.image;
        const bounds = Box.make({ x: 0, y: 0, width, height });
        return OverlayDialog(h, {
            key: 'dialog',
            id: popupId,
            title: label,
            open,
            placement: 'full',
            onOpen: (requested) => (requested ? undefined : Message.Closed()),
            children: () =>
                PanZoomArea(h, {
                    key: `area-${index}`,
                    props: PanZoomArea.Options.make({ label, bounds, natural: Box.Size.make({ width, height }), wheel: 'zoom', doubleClick }),
                    onEmit: { Changed: () => undefined },
                    view: ({ transform, frame, plane, content, actions }) => {
                        const keys = transform.isFitted ? arrowKeys : createPageShortcuts(ends);
                        return h.div
                            .attrs({ class: 'part-root part-Lightbox-root' })
                            .on('keydown', keys, { preventDefault: true })
                            .children(
                                h.div
                                    .class('part-slide', 'part-Lightbox-slide')
                                    .on('dragstart', () => undefined, { preventDefault: 'always' })
                                    .onMount(
                                        Swipe.TrackSwipe({ directions: transform.isFitted ? Struct.keys(swipes).filter((direction) => swipes[direction] !== index) : [] }).pipe(
                                            Mount.map((event) => (event._tag === 'Dismissed' ? UndefinedOr.match(swipes[event.direction], { onUndefined: () => Message.Closed(), onDefined: (targetIndex) => Message.Moved({ index: targetIndex }) }) : Component.noop)),
                                        ),
                                    )
                                    .children(
                                        frame(h.div.ref(Frame).class('part-viewport', 'part-Lightbox-viewport'))
                                            .on('keydown', keys, { preventDefault: true })
                                            .style(open ? TransitionPattern.style(pattern, `media-${popupId}`) : {})
                                            .children(plane(h.div).children(content(h.div).children(Picture(h, { key: `picture-${index}`, props: { ...current, sizes: `${Math.ceil(transform.scale * width)}px`, priority: 'visible' }, onEmit: ({ _tag }) => (_tag === 'Reloaded' ? Message.Retried() : undefined) })))),
                                    ),
                                items.length > 1
                                    ? h.div
                                          .class('part-filmstrip', 'part-Lightbox-filmstrip')
                                          .children(
                                              Filmstrip(h, {
                                                  key: 'filmstrip',
                                                  label: text.filmstrip,
                                                  items: items.map((still, itemIndex) => ({ id: `${itemIndex}`, index: itemIndex, still, title: Alt.match(still.alt, { Decorative: () => builtin.position({ position: itemIndex + 1, count: items.length }), Described: ({ text: altText }) => altText }) })),
                                                  current: `${index}`,
                                                  itemAction: (entry) => ({ message: Message.Moved({ index: entry.index }) }),
                                                  item: ({ id, still, title }) =>
                                                      h.div
                                                          .class('part-thumbnail', 'part-Lightbox-thumbnail')
                                                          .children(Picture(h, { key: `thumbnail-${id}-${retries[id] ?? 0}`, props: { ...still, alt: Alt.cases.Decorative.make({}), sizes: `${thumbnailWidth}px`, priority: 'deferred', failure: 'icon' } }), h.span.attr('data-visually-hidden', '').children(title)),
                                                  layout: CollectionHero({ width: thumbnailWidth, neighborScale: 0.85, gap: { hero: 8, neighbors: 6 }, align: 'center' }),
                                              }),
                                          )
                                    : undefined,
                                h.div
                                    .attrs({ class: 'part-controls part-Lightbox-controls' })
                                    .children(
                                        items.length > 1
                                            ? [renderStepButton(-1, text.previous, ChevronLeft), h.span.attrs({ role: 'status', class: 'part-position part-Lightbox-position' }).children(builtin.position({ position: index + 1, count: items.length })), renderStepButton(1, text.next, ChevronRight)]
                                            : undefined,
                                        h.div.attrs({ role: 'group', 'aria-label': text.zoom }).children(actions.out.part(h.button).children(Icon(h, Minus)), actions.fit.part(h.button).children(Icon(h, Maximize)), actions.in.part(h.button).children(Icon(h, Plus))),
                                        h.a.attrs({ href: current.src, rel: 'noreferrer', target: '_blank' }).children(text.original, Icon(h, ArrowUpRight)),
                                    ),
                            );
                    },
                }),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Lightbox };
