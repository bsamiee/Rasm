import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { InputSlider } from '@rasm/web-ui/input/slider';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Span = Schema.Tuple([Schema.Finite, Schema.Finite]);

const Message = UiSchema.TaggedEnum({ Moved: { value: Schema.Finite }, Saved: { value: Schema.Finite }, Spread: { value: Span }, SavedSpread: { value: Span } });

// --- [FIXTURES] ------------------------------------------------------------------------

const percentScale = NumericScale.make({ minimum: 0, maximum: 100, step: 5 });

const scales = { track: percentScale, stars: NumericScale.make({ minimum: 0, maximum: 5, step: 0.5 }), ruler: NumericScale.make({ minimum: -45, maximum: 45, step: 1 }) };

const Page = Html.component({
    name: 'SliderPage',
    props: Schema.Struct({
        presentation: Schema.optionalKey(Schema.Literals(['track', 'ruler', 'stars'])),
        spread: Schema.optionalKey(Schema.Boolean),
        axis: Schema.optionalKey(Schema.Literals(['inline', 'block'])),
        language: Schema.optionalKey(Schema.String),
        savesAlone: Schema.optionalKey(Schema.Boolean),
        empty: Schema.optionalKey(Schema.Boolean),
        disabled: Schema.optionalKey(Schema.Boolean),
    }),
    model: Schema.Struct({ value: Schema.NullOr(Schema.Finite), span: Span, saves: Schema.Array(Schema.String) }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: ({ props: { presentation = 'track', empty } }) => ({ value: empty === true ? null : { track: 40, stars: 2, ruler: 0 }[presentation], span: [20, 60] as const, saves: [] }),
    update: { Moved: ($, { value }) => $.evolve({ value }), Saved: ($, { value }) => $.evolve({ value, saves: (saves) => [...saves, `${value}`] }), Spread: ($, { value }) => $.evolve({ span: value }), SavedSpread: ($, { value }) => $.evolve({ span: value, saves: (saves) => [...saves, value.join(' to ')] }) },
    view: (h, { value, span, saves }) => {
        const { presentation = 'track', spread = false, axis = 'inline', savesAlone = false, disabled = false } = h.props;
        const field = { label: 'Volume', value, disabled, ...(!savesAlone && { onUpdate: (next: number) => Message.Moved({ value: next }) }), onCommit: (next: number) => Message.Saved({ value: next }) };
        const sliders = { track: () => InputSlider(h, { ...field, scale: scales.track, axis }), ruler: () => InputSlider(h, { ...field, scale: scales.ruler, presentation: 'ruler' }), stars: () => InputSlider(h, { ...field, scale: scales.stars, presentation: 'stars' }) };
        return h.main.children(
            spread ? InputSlider(h, { label: 'Price', scale: percentScale, value: span, range: true, thumbs: ['From', 'To'], minStepsBetweenValues: 2, onUpdate: (next) => Message.Spread({ value: next }), onCommit: (next) => Message.SavedSpread({ value: next }) }) : sliders[presentation](),
            h.output.attr('aria-label', 'Value').children(spread ? span.join(' to ') : `${value}`),
            h.output.attr('aria-label', 'Saves').children(saves.join(', ')),
        );
    },
});

const Region = Html.component({ name: 'SliderRegion', props: Page.props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale(h.props.language ?? 'en') }, view: (region) => h.div.attrs(region).children(Page(h, { props: h.props })) }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SliderCases = Case.make(Region, {
    track: { props: {} },
    persian: { props: { language: 'fa' } },
    upright: { props: { axis: 'block' } },
    spread: { props: { spread: true } },
    savesAlone: { props: { savesAlone: true } },
    empty: { props: { empty: true } },
    disabled: { props: { disabled: true } },
    ruler: { props: { presentation: 'ruler' } },
    stars: { props: { presentation: 'stars' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SliderCases };
