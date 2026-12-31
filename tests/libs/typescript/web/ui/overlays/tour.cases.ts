import { Localized } from '@rasm/web-ui/localized';
import { OverlayTour } from '@rasm/web-ui/overlays/tour';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Stepped: { step: Schema.NullOr(Schema.Int), ending: Schema.String }, Pressed: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Studio = Html.component({ name: 'Studio', props: Schema.Struct({ language: Schema.optionalKey(Schema.String) }), model: Schema.Struct({ events: Schema.Array(Schema.String), presses: Schema.Int }), message: Message, reads: Localized.reads }).make({
    init: () => ({ events: [], presses: 0 }),
    update: { Stepped: ($, { step, ending }) => $.evolve({ events: (previous) => [...previous, `${step ?? ending}`] }), Pressed: ($) => $.evolve({ presses: (count) => count + 1 }) },
    view: (h, { events, presses }) =>
        Localized(h, {
            props: { locale: new Intl.Locale(h.props.language ?? 'en') },
            view: (attributes) =>
                h.main.attrs(attributes).children(
                    h.button.id('tools').on('click', Message.Pressed()).children('Tools'),
                    h.button.id('hidden').attr('hidden', '').children('Hidden'),
                    h.div.key('between').style({ blockSize: '3000px' }),
                    h.button.id('layers').children('Layers'),
                    h.div.key('below').style({ blockSize: '3000px' }),
                    h.output.attr('aria-label', 'Steps').children(events.join(' ')),
                    h.output.attr('aria-label', 'Presses').children(`${presses}`),
                    OverlayTour(h, {
                        label: 'Drawing tools',
                        steps: [
                            { target: 'tools', title: 'Pick a tool', children: () => h.p.children('Each tool draws one thing') },
                            { target: 'hidden', title: 'Never seen', children: () => undefined },
                            { target: 'layers', title: 'Name a layer', children: () => undefined },
                        ],
                        onStep: (step, ending = 'dismissed') => Message.Stepped({ step, ending }),
                    }),
                ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TourCases = Case.make(Studio, { page: { props: {} }, persian: { props: { language: 'fa' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TourCases };
