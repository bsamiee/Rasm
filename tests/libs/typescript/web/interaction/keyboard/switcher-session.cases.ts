import { Shortcuts } from '@rasm/web-interaction/keyboard/shortcuts';
import { SwitcherSession } from '@rasm/web-interaction/keyboard/switcher-session';
import { Effect, Schema, Stream } from 'effect';
import { Command, Subscription, UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const { Event, State } = SwitcherSession;

const Message = UiSchema.TaggedEnum({ Stepped: {}, Happened: { event: Event } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const reveal = Command.make('Reveal', { args: {} }, () => Effect.as(Effect.sleep('120 millis'), Message.Happened({ event: Event.Revealed() })));

const matching = (sheets: readonly string[], session: typeof State.Type) => (State.guards.Latched(session) ? sheets.filter((sheet) => sheet.toLowerCase().includes(session.query)) : sheets);

// --- [FIXTURES] ------------------------------------------------------------------------

const SheetSwitcher = Html.component({ name: 'SheetSwitcher', props: Schema.Struct({ sheets: Schema.Array(Schema.String) }), model: Schema.Struct({ session: State, at: Schema.Int, open: Schema.String }), message: Message }).make({
    init: ($) => ({ session: SwitcherSession.initial, at: 0, open: $.props.sheets[0] ?? '' }),
    subscriptions: ({ model: { session } }) => {
        const held = SwitcherSession.isHeld(session);
        return [
            Shortcuts({ next: { hotkey: 'Alt+Q' } }, () => Message.Stepped()),
            held &&
                Subscription.make(
                    'released',
                    Stream.suspend(() => Stream.map(SwitcherSession.modifierRelease(document), () => Message.Happened({ event: Event.Released() }))),
                ),
            held &&
                Subscription.make(
                    'typed',
                    Stream.suspend(() => Stream.map(SwitcherSession.letters(document), (text) => Message.Happened({ event: Event.Typed({ text }) }))),
                ),
        ];
    },
    update: {
        Stepped: ($) => $.evolve({ session: SwitcherSession.transition($.model.session, Event.Invoked()), at: (at) => at + 1 }).run(reveal.make({})),
        Happened: ($, { event }) => {
            const session = SwitcherSession.transition($.model.session, event);
            const sheet = $.props.sheets[$.model.at % $.props.sheets.length] ?? $.model.open;
            return State.guards.Committed(session) ? $.set({ session, at: 0, open: sheet }) : $.evolve({ session });
        },
    },
    view: (h, { session, at, open }) => {
        const shown = matching(h.props.sheets, session);
        return h.div.children(
            h.p.children('Hold Alt and press Q'),
            h.input.attr('aria-label', 'Note'),
            State.isAnyOf(['Holding', 'Latched'])(session)
                ? h.ul.attr('aria-label', 'Sheets').children(
                      shown.map((sheet, index) =>
                          h.li
                              .key(sheet)
                              .attr('aria-current', index === at % shown.length ? 'true' : undefined)
                              .style({ background: index === at % shown.length ? 'highlight' : 'canvas' })
                              .children(sheet),
                      ),
                  )
                : undefined,
            h.output.attr('aria-label', 'Session').children(State.guards.Latched(session) ? `Latched ${session.query}` : session._tag),
            h.output.attr('aria-label', 'Open sheet').children(open),
        );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const SwitcherSessionCases = Case.make(SheetSwitcher, { sheets: { props: { sheets: ['Plan', 'Section', 'Elevation', 'Detail'] } } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { SwitcherSessionCases };
