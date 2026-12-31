import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { TransitionPattern } from '@rasm/web-motion/transition-pattern';
import { Localized } from '@rasm/web-ui/localized';
import { Schema } from 'effect';
import { Command, Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button, DialogTrigger } from 'effect/ui/kit';
import { Alt } from '#/view/alt';
import { Picture } from '#/view/picture';

// --- [VALUES] --------------------------------------------------------------------------

const Opener = Html.ref('GalleryOpener', 'button');

// --- [TYPES] ---------------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ Opened: { index: Schema.Int } });
const Message = UiSchema.TaggedEnum({ Pressed: { index: Schema.Int }, Focused: {}, Followed: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Gallery = Html.component({
    name: 'Gallery',
    props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still), label: Schema.NonEmptyString, rowHeight: Schema.NonEmptyString, index: Schema.Int, viewer: Schema.optional(Schema.Struct({ popupId: Schema.NonEmptyString, open: Schema.Boolean })) }),
    model: Schema.Struct({ current: Schema.Int }),
    message: Message,
    events: Events,
    reads: Localized.reads,
}).make({
    init: ($) => ({ current: $.props.index }),
    onPropsChange: (props, previous) => (props.index === previous.index ? undefined : Message.Followed()),
    update: {
        Pressed: ($, { index }) => $.evolve({ current: index }).run(HtmlCommand.focus(Opener.at(index), () => Message.Focused())),
        Focused: ($) => $.emit(Events.Opened({ index: $.model.current })).viewTransition(),
        Followed: ($) => $.evolve({ current: $.props.index }).run(HtmlCommand.ScrollIntoView.make({ ref: Opener.at($.props.index), options: { block: 'nearest', inline: 'nearest' } }).pipe(Command.asNoop)),
    },
    view: (h, { current }) => {
        const { items, label, rowHeight, viewer } = h.props;
        const { position } = Localized.text(h.reads.locale);
        return h.div
            .attrs({ role: 'group', 'aria-label': label, class: 'part-root part-Gallery-root' })
            .style({ '--gallery-row-height': rowHeight })
            .onMount(RovingFocus({ current: `${current}` }).pipe(Mount.map(() => Component.noop)))
            .children(
                items.map((still, index) => {
                    const ratio = still.image.width / still.image.height;
                    const currentViewer = index === current ? viewer : undefined;
                    const element = h.button
                        .ref(Opener.at(index))
                        .attrs({ 'aria-label': Alt.match(still.alt, { Decorative: () => position({ position: index + 1, count: items.length }), Described: ({ text }) => text }), 'data-final-focus': currentViewer?.popupId, class: 'part-opener part-Gallery-opener', [RovingFocus.widget]: '' });
                    const onPress = Message.Pressed({ index });
                    return h.div
                        .key(`${index}`)
                        .attrs({ class: 'part-tile part-Gallery-tile', [RovingFocus.item]: `${index}` })
                        .style({ '--media-aspect-ratio': `${ratio}`, ...(currentViewer?.open === false && TransitionPattern.style('container-transform', `media-${currentViewer.popupId}`)) })
                        .children(
                            Picture(h, { key: `picture-${index}`, props: { ...still, alt: Alt.cases.Decorative.make({}), sizes: `calc(${ratio} * ${rowHeight})`, priority: 'deferred' } }),
                            viewer === undefined ? Button(h, { element, onPress }) : DialogTrigger(h, { element, props: { open: currentViewer?.open === true, popupId: viewer.popupId }, onPress }),
                        );
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gallery };
