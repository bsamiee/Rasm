import { Alt } from '@rasm/web-media/view/alt';
import { Picture } from '@rasm/web-media/view/picture';
import { Array, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Exchanged: {}, Heard: { event: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const PictureExchange = Html.component({ name: 'PictureExchange', props: Schema.Struct({ versions: Schema.Tuple([Schema.String, Schema.String]), retained: Schema.Boolean }), model: Schema.Struct({ shown: Schema.Literals([0, 1]), heard: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ shown: 0, heard: [] }),
    update: { Exchanged: ($) => $.evolve({ shown: 1 }), Heard: ($, { event }) => $.evolve({ heard: Array.append(event) }) },
    view: (h, { shown, heard }) =>
        h.div.children(
            Picture(h, {
                key: 'picture',
                props: { image: { mime: 'image/svg+xml', width: 240, height: 160, color: 'rgb(200 200 200)' }, src: h.props.versions[shown], sources: [], alt: Alt.cases.Described.make({ text: 'Courtyard facade' }), sizes: '240px', priority: 'visible', retained: h.props.retained },
                onEmit: ({ _tag }) => Message.Heard({ event: _tag }),
            }),
            h.button.on('click', Message.Exchanged()).children('Show the edited version'),
            h.output.attr('aria-label', 'Heard').children(heard.join(' ')),
        ),
});

const served = (first: string, second: string) => [`https://pictures.test/${first}`, `https://pictures.test/${second}`] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const PictureCases = Case.make(PictureExchange, { interrupted: { props: { versions: served('purple', 'gray'), retained: false } }, replaced: { props: { versions: served('navy', 'gold'), retained: false } }, retained: { props: { versions: served('teal', 'orange'), retained: true } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PictureCases };
