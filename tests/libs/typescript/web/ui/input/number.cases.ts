import { NumericScale } from '@rasm/web-interaction/scrubbing/numeric-scale';
import { InputNumber } from '@rasm/web-ui/input/number';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Updated: { value: Schema.Finite }, Committed: { value: Schema.Finite }, Cleared: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const Board = Html.component({
    name: 'NumberBoard',
    props: Schema.Struct({ uncontrolled: Schema.Boolean }),
    model: Schema.Struct({ value: Schema.NullOr(Schema.Finite), log: Schema.Array(Schema.String) }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: () => ({ value: null, log: [] }),
    update: {
        Updated: ($, { value }) => $.evolve({ value }),
        Committed: ($, { value }) => $.evolve({ value, log: [...$.model.log, `${value}`] }),
        Cleared: ($) => $.evolve({ value: null, log: [...$.model.log, 'cleared'] }),
    },
    view: (h, { value, log }) =>
        h.div
            .style({ inlineSize: '320px', padding: '16px' })
            .children(
                InputNumber(h, {
                    label: 'Radius',
                    unit: 'px',
                    scale: NumericScale.make({ minimum: 0, maximum: 20, step: 0.5 }),
                    value,
                    onCommit: (next) => Message.Committed({ value: next }),
                    onClear: Message.Cleared(),
                    ...(!h.props.uncontrolled && { onUpdate: (next: number) => Message.Updated({ value: next }) }),
                }),
                h.output.attr('aria-label', 'Value').children(`${value ?? 'none'}`),
                h.output.attr('aria-label', 'Reports').children(log.join(' | ')),
            ),
});

const Page = Html.component({ name: 'NumberPage', props: Schema.Struct({ uncontrolled: Schema.Boolean, locale: Schema.Literals(['en', 'fa']) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale(h.props.locale) }, view: ({ lang, dir }) => h.main.attrs({ lang, dir }).children(Board(h, { props: { uncontrolled: h.props.uncontrolled } })) }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const NumberCases = Case.make(Page, { steps: { props: { uncontrolled: false, locale: 'fa' } }, uncontrolled: { props: { uncontrolled: true, locale: 'en' } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { NumberCases };
