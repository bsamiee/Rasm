import { SpatialNavigation } from '@rasm/web-ui/interaction/spatial-navigation';
import { Messages } from '@rasm/web-ui/messages';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { Picture } from '#/view/picture';

// --- [CONSTANTS] -----------------------------------------------------------------------

const undetermined = new Intl.Locale('und');

// --- [MODELS] --------------------------------------------------------------------------

const Events = UiSchema.TaggedEnum({ Opened: { index: Schema.Int } });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Gallery = Html.component({
    name: 'MediaGallery',
    props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still), label: Schema.NonEmptyString, row: Schema.NonEmptyString, index: Schema.Int }),
    model: Schema.Null,
    message: Events,
    events: Events,
    reads: { locale: { provider: Messages.Locale, optional: true } },
}).make({
    init: () => null,
    update: ($, event) => $.emit(event),
    view: (h) => {
        const { items, label, row, index } = h.props;
        const { position } = Messages.builtin(h.reads.locale ?? undetermined);
        return SpatialNavigation(h, {
            key: 'navigation',
            props: { focused: index },
            view: (navigation) =>
                navigation
                    .grid(h.div)
                    .attrs({ role: 'group', 'aria-label': label, 'data-media-gallery': '' })
                    .style({ '--media-gallery-row': row })
                    .children(
                        items.map((still, at) => {
                            const ratio = still.image.width / still.image.height;
                            const opened = Events.Opened({ index: at });
                            return navigation
                                .item(h.div.key(`${at}`), at)
                                .attrs({
                                    role: 'button',
                                    'aria-label': Picture.Alt.match(still.alt, { Decorative: () => position({ position: at + 1, count: items.length }), Described: ({ text }) => text }),
                                    'data-media-gallery-tile': '',
                                })
                                .style({ '--media-ratio': `${ratio}` })
                                .on('click', opened)
                                .on(
                                    'keydown',
                                    HtmlKeyboard.shortcuts([
                                        { key: 'Enter', message: opened },
                                        { key: ' ', message: opened },
                                    ]),
                                    { preventDefault: true },
                                )
                                .children(Picture(h, { key: `picture-${at}`, props: { ...still, alt: Picture.Alt.cases.Decorative.make({}), sizes: `calc(${ratio} * ${row})`, priority: 'deferred' } }));
                        }),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gallery };
