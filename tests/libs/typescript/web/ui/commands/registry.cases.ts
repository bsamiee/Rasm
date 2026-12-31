import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { CommandRegistry } from '@rasm/web-ui/commands/registry';
import { Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Ran: { id: Schema.String }, Rebound: {}, Offered: {}, Redrawn: {}, Opened: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const command = (id: string, label: string) => ({ id, label, message: Message.Ran({ id }) });

const Sheet = Html.component({ name: 'Sheet', model: Schema.Struct({ runs: Schema.Array(Schema.String), hasGrid: Schema.Boolean, hasLaterOffer: Schema.Boolean, draws: Schema.Int, isOpen: Schema.Boolean }), message: Message }).make({
    init: () => ({ runs: [], hasGrid: false, hasLaterOffer: false, draws: 0, isOpen: false }),
    update: { Ran: ($, { id }) => $.evolve({ runs: (runs) => [...runs, id] }), Rebound: ($) => $.evolve({ hasGrid: (value) => !value }), Offered: ($) => $.evolve({ hasLaterOffer: (value) => !value }), Redrawn: ($) => $.evolve({ draws: (count) => count + 1 }), Opened: ($) => $.evolve({ isOpen: true }) },
    view: (h, { runs, hasGrid, hasLaterOffer, draws, isOpen }) =>
        CommandRegistry(h, {
            view: () =>
                h.main.children(
                    CommandRegistry.offer(h, [{ ...command('save', `Save ${draws}`), shortcut: 'Alt+K' }, ...(hasGrid ? [{ id: 'grid', label: 'Grid', shortcut: 'Alt+G' as const, message: Message.Redrawn() }] : [])], { key: 'sheet' }),
                    hasLaterOffer ? CommandRegistry.offer(h, [{ id: 'save-all', label: 'Save all', shortcut: 'Alt+K', message: Message.Redrawn() }], { key: 'set' }) : undefined,
                    isOpen
                        ? h.section
                              .key('panel')
                              .children(
                                  'Panel',
                                  CommandRegistry.offer(h, [{ ...command('lock', 'Lock'), shortcut: 'Alt+L' }], { key: 'panel' }),
                                  h.div.onMount(KeyScope({ scope: 'inspector' })).children('Inspector', CommandRegistry.offer(h, [{ ...command('mute', 'Mute'), shortcut: 'Alt+M' }], { key: 'inspector' })),
                                  h.output.attr('aria-label', 'Commands').children(runs.join(' ')),
                              )
                        : undefined,
                    h.button.on('click', Message.Opened()).children('Open'),
                    h.button.on('click', Message.Rebound()).children('Rebind'),
                    h.button.on('click', Message.Offered()).children('Offer'),
                    h.button.on('click', Message.Redrawn()).children('Redraw'),
                    h.output.attr('aria-label', 'Runs').children(`${runs.length}`),
                ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const RegistryCases = Case.make(Sheet, { page: { layer: AtomRegistry.layer } } as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { RegistryCases };
