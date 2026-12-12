import { SpatialNavigation } from '@rasm/web-ui/interaction/spatial-navigation';
import { Messages } from '@rasm/web-ui/messages';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Alt } from '#/view/alt';
import { Picture } from '#/view/picture';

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
    update: ($, event) => $.emit(event).viewTransition(),
    view: (h) => {
        const { items, label, row, index } = h.props;
        const { position } = Messages.builtin(h.reads.locale);
        return SpatialNavigation(h, {
            key: 'navigation',
            props: { focused: index },
            onEmit: { Moved: () => undefined, Activated: ({ index: at }) => Events.Opened({ index: at }) },
            view: (navigation) =>
                navigation
                    .grid(h.div)
                    .attrs({ role: 'group', 'aria-label': label, 'data-media-gallery': '' })
                    .style({ '--media-gallery-row': row })
                    .children(
                        items.map((still, at) => {
                            const ratio = still.image.width / still.image.height;
                            return navigation
                                .item(h.div.key(`${at}`), at)
                                .attrs({
                                    role: 'button',
                                    'aria-label': Alt.match(still.alt, { Decorative: () => position({ position: at + 1, count: items.length }), Described: ({ text }) => text }),
                                    'data-media-gallery-tile': '',
                                })
                                .style({ '--media-ratio': `${ratio}` })
                                .on('click', Events.Opened({ index: at }))
                                .children(Picture(h, { key: `picture-${at}`, props: { ...still, alt: Alt.cases.Decorative.make({}), sizes: `calc(${ratio} * ${row})`, priority: 'deferred' } }));
                        }),
                    ),
        });
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Gallery };
