import { Locale } from '@rasm/intl/locale';
import { Alt } from '@rasm/web-media/view/alt';
import { Gallery } from '@rasm/web-media/view/gallery';
import { Lightbox } from '@rasm/web-media/view/lightbox';
import { Picture } from '@rasm/web-media/view/picture';
import { Localized } from '@rasm/web-ui/localized';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Opened: { index: Schema.Int }, Moved: { index: Schema.Int }, Closed: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Album = Html.component({ name: 'Album', props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still), locale: Locale }), model: Schema.Struct({ index: Schema.Int, open: Schema.Boolean }), message: Message }).make({
    init: () => ({ index: 0, open: false }),
    update: { Opened: (_, { index }) => ({ index, open: true }), Moved: ($, { index }) => $.evolve({ index }), Closed: ($) => $.evolve({ open: false }) },
    view: (h, { index, open }) => {
        const { items, locale } = h.props;
        return Localized(h, {
            props: { locale },
            view: ({ lang, dir }) =>
                h.div
                    .attrs({ lang, dir })
                    .style({ inlineSize: '640px' })
                    .children(
                        h.button.style({ padding: '8px' }).children('Before'),
                        Gallery(h, { key: 'gallery', props: { items, label: 'Harbour library', rowHeight: '120px', index, viewer: { popupId: 'harbour', open } }, onEmit: { Opened: (event) => Message.Opened(event) } }),
                        h.button.style({ padding: '8px' }).children('After'),
                        Lightbox(h, { key: 'lightbox', props: { items, index, open, label: 'Harbour library', popupId: 'harbour' }, onEmit: { Moved: (event) => Message.Moved(event), Closed: () => Message.Closed() } }),
                    ),
        });
    },
});

const still = (text: string, width: number) =>
    Picture.Still.make({ image: { mime: 'image/svg+xml', width, height: 160 }, src: `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="160"><rect width="${width}" height="160" fill="teal"/></svg>`)}`, sources: [], alt: Alt.cases.Described.make({ text }) });

const items = [still('Quay', 240), still('Section', 320), still('Reading room', 200), still('Stair', 240), still('Roof', 320), still('Joint', 200)] as const;

const locale = new Intl.Locale('en');

// --- [COMPOSITION] ---------------------------------------------------------------------

const GalleryCases = Case.make(Album, {
    album: { props: { items, locale } },
    mirrored: { props: { items, locale: new Intl.Locale('fa') } },
    unavailable: { props: { items: [Picture.Still.make({ ...items[0], src: 'data:image/png,' }), items[1]], locale } },
    interrupted: { props: { items: [Picture.Still.make({ ...items[0], src: 'https://pictures.test/purple' }), items[1]], locale } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { GalleryCases };
