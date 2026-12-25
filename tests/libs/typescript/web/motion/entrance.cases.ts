import { Entrance } from '@rasm/web-motion/entrance';
import { Presence } from '@rasm/web-motion/presence';
import { Schema } from 'effect';
import { Component, Mount, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Reported: { isShown: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const Column = Html.component({ name: 'Column', props: Entrance.Args, model: Schema.Struct({ reports: Schema.String }), message: Message }).make({
    init: () => ({ reports: '' }),
    update: { Reported: ($, { isShown }) => $.set({ reports: `${$.model.reports} ${isShown ? 'in' : 'out'}`.trim() }) },
    view: (h, { reports }) =>
        h.div.children(
            h.section
                .attrs({ tabindex: '0', 'aria-label': 'Frame' })
                .style({ blockSize: '300px', inlineSize: '240px', overflow: 'auto' })
                .children(
                    ['First', 'Second', 'Third'].map((name) => {
                        const card = h.div
                            .key(name)
                            .attrs({ role: 'img', 'aria-label': name, 'data-presence': '' })
                            .style({ ...Presence.style({ enter: { opacity: 0, y: '40px' } }), blockSize: '200px', marginBlockEnd: '200px', background: 'var(--color-accent-fill, teal)' });
                        const entrance = Entrance(h.props);
                        return name === 'Second' ? card.onMount(entrance.pipe(Mount.map((event) => Message.Reported(event)))) : card.onMount(entrance.pipe(Mount.map(() => Component.noop)));
                    }),
                ),
            h.output(reports),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const EntranceCases = Case.make(Column, { once: { props: { amount: 0.5 } }, whole: { props: { amount: 1 } }, repeated: { props: { amount: 0.5, repeat: true } } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { EntranceCases };
