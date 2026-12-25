import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Collapsible } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Toggled: { open: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Disclosure = Html.component({ name: 'Disclosure', props: Schema.Struct({ folds: Schema.Boolean }), model: Schema.Struct({ open: Schema.Boolean }), message: Message }).make({
    init: () => ({ open: true }),
    update: { Toggled: ($, { open }) => $.set({ open }) },
    view: (h, { open }) =>
        Collapsible(h, {
            props: { open },
            onEmit: { Toggled: ({ open: next }) => Message.Toggled({ open: next }), Settled: () => undefined },
            view: (collapsible) =>
                h.section.children(
                    collapsible.trigger(h.button).children('Structure'),
                    collapsible
                        .panel(h.div.attrs({ role: 'region', 'aria-label': 'Structure', 'data-presence': h.props.folds ? 'size' : '' }).style({ '--presence-size': 'var(--collapsible-panel-height)', '--enter-y': '-0.5rem' }))
                        ?.children(h.p.style({ blockSize: '120px', margin: '0' }).children('Glued laminated timber on concrete plinths')),
                ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DisclosureCases = Case.make(Disclosure, { fade: { props: { folds: false } }, fold: { props: { folds: true } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DisclosureCases };
