import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Moved: { to: Schema.Finite } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Slider = Html.component({ name: 'Slider', props: Schema.Struct({}), model: Schema.Struct({ to: Schema.Finite }), message: Message }).make({
    init: () => ({ to: 0 }),
    update: { Moved: ($, { to }) => $.set({ to }) },
    view: (h, { to }) =>
        h.div.children(
            h.input.attrs({ type: 'range', 'aria-label': 'Open', min: '-0.5', max: '1.5', step: '0.25', value: `${to}` }).on('input', ({ value }) => Message.Moved({ to: Number(value) })),
            h.div.attrs({ role: 'img', 'aria-label': 'Door', 'data-scrub': '' }).style({ '--scrub': `${to}`, '--scrub-keyframes': 'door', inlineSize: '100px', blockSize: '100px', background: 'var(--color-accent-fill, teal)' }),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ScrubCases = Case.make(Slider, { door: { props: {} } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScrubCases };
