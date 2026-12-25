import { RovingFocus } from '@rasm/web-interaction/focus/roving';
import { TransitionPattern } from '@rasm/web-motion/transition-pattern';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { Command, Component, Mount, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Button, DialogTrigger } from 'effect/ui/kit';
import { Alt } from '#/view/alt';
import { Picture } from '#/view/picture';

// --- [TYPES] ---------------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ Opened: { index: Schema.Int } });

const Message = UiSchema.TaggedEnum({ Pressed: { index: Schema.Int }, Focused: {}, Followed: {} });

const Opener = Html.ref('GalleryOpener', 'button');

// --- [OPERATIONS] ----------------------------------------------------------------------

const Gallery = Html.component({
    name: 'Gallery',
    props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still), label: Schema.NonEmptyString, rowHeight: Schema.NonEmptyString, index: Schema.Int, viewer: Schema.optional(Schema.Struct({ popupId: Schema.NonEmptyString, open: Schema.Boolean })) }),
    model: Schema.Struct({ current: Schema.Int }),
    message: Message,
    events: Events,
    reads: { locale: { provider: LocaleProvider, optional: true } },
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
        const { position } = LocaleProvider.text(h.reads.locale);
        return h.div
            .attrs({ role: 'group', 'aria-label': label, part: 'root Gallery-root' })
            .style({ '--gallery-row-height': rowHeight })
            .onMount(RovingFocus({ current: `${current}` }).pipe(Mount.map(() => Component.noop)))
            .children(
                items.map((still, at) => {
                    const ratio = still.image.width / still.image.height;
                    const rests = at === current ? viewer : undefined;
                    const element = h.button.ref(Opener.at(at)).attrs({ 'aria-label': Alt.match(still.alt, { Decorative: () => position({ position: at + 1, count: items.length }), Described: ({ text }) => text }), 'data-final-focus': rests?.popupId, part: 'opener Gallery-opener', [RovingFocus.widget]: '' });
                    const onPress = Message.Pressed({ index: at });
                    return h.div
                        .key(`${at}`)
                        .attrs({ part: 'tile Gallery-tile', [RovingFocus.item]: `${at}` })
                        .style({ '--media-aspect-ratio': `${ratio}`, ...(rests?.open === false && TransitionPattern.style('container-transform', `media-${rests.popupId}`)) })
                        .children(
                            Picture(h, { key: `picture-${at}`, props: { ...still, alt: Alt.cases.Decorative.make({}), sizes: `calc(${ratio} * ${rowHeight})`, priority: 'deferred' } }),
                            viewer === undefined ? Button(h, { element, onPress }) : DialogTrigger(h, { element, props: { open: rests?.open === true, popupId: viewer.popupId }, onPress }),
                        );
                }),
            );
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gallery };
