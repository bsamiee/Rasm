import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const keys = { layer: { hotkey: 'Delete', scope: 'layers' }, style: { hotkey: 'Delete', scope: 'styles' }, keep: { hotkey: 'K', scope: 'question' }, help: { hotkey: '?' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Ran: { command: Schema.String }, Asked: { asking: Schema.Boolean } });

// --- [FIXTURES] ------------------------------------------------------------------------

const PlanEditor = Html.component({ name: 'PlanEditor', model: Schema.Struct({ log: Schema.Array(Schema.String), asking: Schema.Boolean }), message: Message }).make({
    init: () => ({ log: [], asking: false }),
    subscriptions: () => [Shortcuts(keys, (command) => Message.Ran({ command }))],
    update: { Ran: ($, { command }) => $.evolve({ log: [...$.model.log, command] }), Asked: ($, { asking }) => $.evolve({ asking }) },
    view: (h, { log, asking }) =>
        h.div.children(
            ['layers', 'styles'].map((scope) =>
                h.section
                    .key(scope)
                    .attr('aria-label', scope)
                    .onMount(KeyScope({ scope }))
                    .children(h.button.children(`Rename ${scope}`)),
            ),
            h.p.children('Sheet A-101'),
            h.button.on('click', Message.Asked({ asking: !asking })).children('Ask'),
            asking
                ? h.div
                      .attrs({ role: 'group', 'aria-label': 'Keep the drawing?' })
                      .onMount(KeyScope({ scope: 'question', active: true, exclusive: true }))
                      .children('Keep the drawing?')
                : undefined,
            h.output.attr('aria-label', 'Reports').children(log.join(' ')),
        ),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const KeyScopeCases = Case.make(PlanEditor, { panes: {}, asking: { messages: [Message.Asked({ asking: true })] } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { KeyScopeCases };
