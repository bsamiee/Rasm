import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { CommandRegistry } from '@rasm/web-ui/commands/registry';
import { Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Ran: {}, Rebound: {}, Offered: {}, Redrawn: {}, Opened: {} });

const Sheet = Html.component({ name: 'Sheet', model: Schema.Struct({ runs: Schema.Int, hasGrid: Schema.Boolean, hasLaterOffer: Schema.Boolean, draws: Schema.Int, isOpen: Schema.Boolean }), message: Message }).make({
    init: () => ({ runs: 0, hasGrid: false, hasLaterOffer: false, draws: 0, isOpen: false }),
    update: { Ran: ($) => $.evolve({ runs: (count) => count + 1 }), Rebound: ($) => $.evolve({ hasGrid: (value) => !value }), Offered: ($) => $.evolve({ hasLaterOffer: (value) => !value }), Redrawn: ($) => $.evolve({ draws: (count) => count + 1 }), Opened: ($) => $.evolve({ isOpen: true }) },
    view: (h, { runs, hasGrid, hasLaterOffer, draws, isOpen }) =>
        CommandRegistry(h, {
            view: () =>
                h.main.children(
                    CommandRegistry.offer(h, [{ id: 'save', label: `Save ${draws}`, shortcut: 'Alt+K', message: Message.Ran() }, ...(hasGrid ? [{ id: 'grid', label: 'Grid', shortcut: 'Alt+G' as const, message: Message.Redrawn() }] : [])], { key: 'sheet' }),
                    hasLaterOffer ? CommandRegistry.offer(h, [{ id: 'save-all', label: 'Save all', shortcut: 'Alt+K', message: Message.Redrawn() }], { key: 'set' }) : undefined,
                    isOpen
                        ? h.section
                              .key('panel')
                              .children(
                                  'Panel',
                                  CommandRegistry.offer(h, [{ id: 'lock', label: 'Lock', shortcut: 'Alt+L', message: Message.Ran() }], { key: 'panel' }),
                                  h.div.onMount(KeyScope({ scope: 'inspector' })).children('Inspector', CommandRegistry.offer(h, [{ id: 'mute', label: 'Mute', shortcut: 'Alt+M', message: Message.Ran() }], { key: 'inspector' })),
                              )
                        : undefined,
                    h.button.on('click', Message.Opened()).children('Open'),
                    h.button.on('click', Message.Rebound()).children('Rebind'),
                    h.button.on('click', Message.Offered()).children('Offer'),
                    h.button.on('click', Message.Redrawn()).children('Redraw'),
                    h.output.attr('aria-label', 'Runs').children(`${runs}`),
                ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const RegistryCases = Case.make(Sheet, { page: { layer: AtomRegistry.layer } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RegistryCases };
