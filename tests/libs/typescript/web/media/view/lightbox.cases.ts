import { Alt } from '@rasm/web-media/view/alt';
import { Lightbox } from '@rasm/web-media/view/lightbox';
import { Picture } from '@rasm/web-media/view/picture';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { index: Schema.Int }, Closed: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Slideshow = Html.component({ name: 'Slideshow', props: Schema.Struct({ items: Schema.NonEmptyArray(Picture.Still) }), model: Schema.Struct({ index: Schema.Int, open: Schema.Boolean }), message: Message }).make({
    init: () => ({ index: 0, open: true }),
    update: { Moved: ($, { index }) => $.evolve({ index }), Closed: ($) => $.evolve({ open: false }) },
    view: (h, { index, open }) => Lightbox(h, { props: { items: h.props.items, index, open, label: 'Project gallery' }, onEmit: { Moved: (event) => Message.Moved(event), Closed: () => Message.Closed() } }),
});

const still = (text: string) =>
    Picture.Still.make({ image: { mime: 'image/svg+xml', width: 240, height: 160 }, src: `data:image/svg+xml,${encodeURIComponent('<svg xmlns="http://www.w3.org/2000/svg" width="240" height="160"><rect width="240" height="160" fill="teal"/></svg>')}`, sources: [], alt: Alt.cases.Described.make({ text }) });

// --- [COMPOSITION] ---------------------------------------------------------------------

const LightboxCases = Case.make(Slideshow, { gallery: { props: { items: [still('Courtyard facade'), still('South elevation'), still('Roof light')] } }, interrupted: { props: { items: [Picture.Still.make({ ...still('Courtyard facade'), src: 'https://pictures.test/purple' }), still('South elevation')] } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { LightboxCases };
