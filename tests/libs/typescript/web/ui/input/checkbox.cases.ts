import { decorate } from '@rasm/web-ui/decorate';
import { InputCheckbox } from '@rasm/web-ui/input/checkbox';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Set: { name: Schema.String, checked: Schema.Boolean }, Sent: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const PrintSettings = Html.component({ name: 'PrintSettings', props: Schema.Struct({ dir: Schema.Literals(['ltr', 'rtl']), busy: Schema.Boolean }), model: Schema.Struct({ layers: Schema.Union([Schema.Boolean, Schema.Literal('mixed')]), grid: Schema.Boolean, sent: Schema.Int }), message: Message }).make({
    init: () => ({ layers: 'mixed', grid: false, sent: 0 }),
    update: { Set: ($, { name, checked }) => $.evolve({ [name]: checked }), Sent: ($) => $.evolve({ sent: $.model.sent + 1 }) },
    view: (h, { layers, grid, sent }) =>
        decorate(h.form, 'stack')
            .attr('dir', h.props.dir)
            .on('submit', Message.Sent(), { preventDefault: true })
            .children(
                InputCheckbox(h, { key: 'All layers', label: 'All layers', description: 'Hidden ones too', value: layers, onUpdate: (checked) => Message.Set({ name: 'layers', checked }) }),
                InputCheckbox(h, { key: 'Show grid', label: 'Show grid', presentation: 'switch', busy: h.props.busy, value: grid, onUpdate: (checked) => Message.Set({ name: 'grid', checked }) }),
                InputCheckbox(h, { key: 'Watermark', label: 'Watermark', value: true, disabled: 'Set by the organization' }),
                InputCheckbox(h, { key: 'Guides', label: 'Guides', value: 'mixed' }),
                h.button.children('Print'),
                h.output.attr('aria-label', 'Values').children(`${layers} ${grid} ${sent}`),
            ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const CheckboxCases = Case.make(PrintSettings, { ltr: { props: { dir: 'ltr', busy: false } }, rtl: { props: { dir: 'rtl', busy: false } }, busy: { props: { dir: 'ltr', busy: true } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CheckboxCases };
