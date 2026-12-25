import { LayoutTransition } from '@rasm/web-motion/layout-transition';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Collapsible } from 'effect/ui/kit';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Toggled: { open: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Disclosure = Html.component({ name: 'Disclosure', props: Schema.Struct({ collapse: Schema.Boolean }), model: Schema.Struct({ open: Schema.Boolean }), message: Message }).make({
    init: () => ({ open: true }),
    update: { Toggled: ($, { open }) => $.set({ open }) },
    view: (h, { open }) =>
        Collapsible(h, {
            props: { open },
            onEmit: { Toggled: ({ open: next }) => Message.Toggled({ open: next }), Settled: () => undefined },
            view: (collapsible) =>
                h.section
                    .onMount(LayoutTransition({}))
                    .children(
                        collapsible.trigger(h.button).children('Structure'),
                        collapsible
                            .panel(h.div.attrs({ role: 'region', 'aria-label': 'Structure', 'data-presence': '', 'data-collapse': h.props.collapse ? '' : undefined }).style({ background: 'var(--color-panel, whitesmoke)' }))
                            ?.children(h.p.style({ blockSize: '120px', margin: '0' }).children('Glued laminated timber on concrete plinths')),
                        h.p.attrs({ role: 'note' }).style({ margin: '0' }).children('Stands below the panel'),
                    ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DisclosureCases = Case.make(Disclosure, { fade: { props: { collapse: false } }, collapse: { props: { collapse: true } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { DisclosureCases };
