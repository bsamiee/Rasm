import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayTour } from '@rasm/web-ui/overlays/tour';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Stepped: { step: Schema.NullOr(Schema.Int), ending: Schema.String }, Pressed: {} });

const Studio = Html.component({ name: 'Studio', props: Schema.Struct({ language: Schema.optionalKey(Schema.String) }), model: Schema.Struct({ events: Schema.Array(Schema.String), presses: Schema.Int }), message: Message }).make({
    init: () => ({ events: [], presses: 0 }),
    update: { Stepped: ($, { step, ending }) => $.evolve({ events: (previous) => [...previous, `${step ?? ending}`] }), Pressed: ($) => $.evolve({ presses: (count) => count + 1 }) },
    view: (h, { events, presses }) => {
        const locale = new Intl.Locale(h.props.language ?? 'en');
        return LocaleProvider.region(h, {
            locale,
            view: (region, attributes) =>
                region.main.attrs(attributes).children(
                    region.button.id('tools').on('click', Message.Pressed()).children('Tools'),
                    region.button.id('hidden').attr('hidden', '').children('Hidden'),
                    region.div.key('between').style({ blockSize: '3000px' }),
                    region.button.id('layers').children('Layers'),
                    region.div.key('below').style({ blockSize: '3000px' }),
                    region.output.attr('aria-label', 'Steps').children(events.join(' ')),
                    region.output.attr('aria-label', 'Presses').children(`${presses}`),
                    OverlayTour(region, {
                        label: 'Drawing tools',
                        steps: [
                            { target: 'tools', title: 'Pick a tool', children: () => region.p.children('Each tool draws one thing') },
                            { target: 'hidden', title: 'Never seen', children: () => undefined },
                            { target: 'layers', title: 'Name a layer', children: () => undefined },
                        ],
                        onStep: (step, ending = 'dismissed') => Message.Stepped({ step, ending }),
                    }),
                ),
        });
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TourCases = Case.make(Studio, { page: { props: {} }, persian: { props: { language: 'fa' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TourCases };
