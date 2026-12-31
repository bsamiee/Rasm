import { ReservedKeys } from '@rasm/web-interaction/keyboard/reserved';
import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [VALUES] --------------------------------------------------------------------------

const Deck = Html.ref('Deck', 'main');

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Asked: {}, Answered: { answer: Schema.String }, Ran: { command: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const PlanDeck = Html.component({ name: 'PlanDeck', model: Schema.String, message: Message }).make({
    init: () => '',
    subscriptions: () => [Shortcuts({ next: { hotkey: 'N' } }, (command) => Message.Ran({ command }))],
    update: { Asked: ($) => $.run(Command.map(ReservedKeys.Lock.make({ ref: Deck, codes: ['Escape'] }), (answer) => Message.Answered({ answer }))), Answered: (_, { answer }) => answer, Ran: ($, { command }) => `${$.model} ${command}` },
    view: (h, answer) => h.main.ref(Deck).children(h.button.on('click', Message.Asked()).children('Present'), h.output.attr('aria-label', 'Reports').children(answer)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ReservedKeysCases = Case.make(PlanDeck, { deck: {} } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReservedKeysCases };
