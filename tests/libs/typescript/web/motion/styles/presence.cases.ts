import { Presence } from '@rasm/web-motion/presence';
import { Schema } from 'effect';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Props = Schema.Struct({ element: Schema.Literals(['dialog', 'popover', 'details']) });

// --- [FIXTURES] ------------------------------------------------------------------------

const Element = Html.component({ name: 'Element', props: Props, model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => {
        const { element } = h.props;
        const shown = { ...Presence.style({ enter: { opacity: 0, y: '1rem' }, exit: { y: '-1rem' } }), inlineSize: '240px' };
        const modal = element === 'dialog';
        return element === 'details'
            ? h.details.attr('data-presence', '').style(shown).children(h.summary('Open'), h.p('Glued laminated timber on concrete plinths'))
            : h.div.children(
                  h.button.attrs({ command: modal ? 'show-modal' : 'show-popover', commandfor: h.id('shown') }).children('Open'),
                  (modal ? h.dialog : h.div.attr('popover', 'auto'))
                      .attrs({ id: h.id('shown'), 'data-presence': '' })
                      .style(shown)
                      .children(h.button.attrs({ command: modal ? 'close' : 'hide-popover', commandfor: h.id('shown') }).children('Close'), h.p('Glued laminated timber on concrete plinths')),
              );
    },
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const PresenceStyleCases = Case.make(Element, { dialog: { props: Props.make({ element: 'dialog' }) }, popover: { props: Props.make({ element: 'popover' }) }, details: { props: Props.make({ element: 'details' }) } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { PresenceStyleCases };
