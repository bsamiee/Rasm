import { translate } from '@rasm/intl/translate';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Schema } from 'effect';
import { Command, type Component, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { DrawerDismissReason } from 'effect/ui/kit';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate('en', { escape: 'Press Escape again to close', again: 'Do that again to close' }, { ar: { escape: 'اضغط Escape مرة أخرى للإغلاق', again: 'كرّر ذلك للإغلاق' }, fa: { escape: 'برای بستن دوباره Escape را بزنید', again: 'برای بستن همان کار را تکرار کنید' } });

// --- [TYPES] ---------------------------------------------------------------------------

const fields = { open: Schema.optional(Schema.Boolean), blockedReason: Schema.optional(Schema.String), confirmBeforeClose: Schema.optional(Schema.Boolean) };

const AccidentalReason = DrawerDismissReason.pick(['escape-key', 'outside-press', 'swipe', 'close-watcher']);

const Model = Schema.Struct({ open: Schema.Boolean, pendingReason: Schema.NullOr(AccidentalReason), refusals: Schema.Int });

const Dismissed = UiSchema.TaggedEnum({ DismissedConfirmation: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const StatusRef = Html.ref('PopupStatus', 'output');

const isDismissed = Schema.is(Dismissed);

const isAccidental = Schema.is(AccidentalReason);

const component = <Props extends Schema.Struct.Type<typeof fields>, Event extends { readonly _tag: string; readonly reason?: string }, Parts extends { readonly popup: View.Part<'div', []> }, R, Rcv, Sh>(
    kit: Component.Headless<Omit<NoInfer<Props>, keyof typeof fields> & { readonly open: boolean }, Event, Parts, R, Rcv, Sh>,
    props: Schema.Codec<Props, unknown>,
) =>
    Html.component({ name: kit.definition.name, props, model: Model, message: Schema.Union([Dismissed, kit.events]), events: kit.events, reads: { locale: { provider: LocaleProvider, optional: true } }, restore: false }).make({
        init: () => ({ open: false, pendingReason: null, refusals: 0 }),
        update: ($, message) => {
            const { open, pendingReason, refusals } = $.model;
            const { open: isOpen = open, blockedReason, confirmBeforeClose = false } = $.props;
            const refuse = (reason: (typeof AccidentalReason)['Type'] | null) => $.set({ open, pendingReason: reason, refusals: refusals + 1 });
            const forward = (event: Event) => {
                const isClose = event._tag === 'RequestedClose';
                return $.set({ open: event._tag === 'RequestedOpen' || (open && !isClose), pendingReason: isOpen && !isClose ? pendingReason : null, refusals }).emit(event);
            };
            const confirmClose = (event: Event) => {
                const { reason } = event;
                return confirmBeforeClose && isAccidental(reason) && reason !== pendingReason ? refuse(reason) : forward(event);
            };
            const handleUnblocked = (event: Event) => (event._tag === 'RequestedClose' ? confirmClose(event) : forward(event));
            const handle = (event: Event) => (event._tag === 'RequestedClose' && blockedReason !== undefined ? refuse(null).run(Command.asNoop(HtmlCommand.Focus.make({ ref: StatusRef }))) : handleUnblocked(event));
            return isDismissed(message) ? $.set({ open, pendingReason: null, refusals }) : handle(message);
        },
        parts: (p, { open, pendingReason, refusals }) => {
            const { open: isOpen = open, blockedReason } = p.props;
            const { escape, again } = texts(p.reads.locale);
            const confirmation = pendingReason === 'escape-key' ? escape : again;
            const text = blockedReason ?? (pendingReason === null ? undefined : confirmation);
            return p.child(kit, {
                props: { ...p.props, open: isOpen },
                onEmit: (event) => event,
                parts: (parts) => ({
                    ...parts,
                    popup: p.part(parts.popup, (b) =>
                        b
                            .on('keydown', ({ key }) => (pendingReason === null || key === 'Escape' ? undefined : Dismissed.DismissedConfirmation()))
                            .on('click', () => (pendingReason === null ? undefined : Dismissed.DismissedConfirmation()))
                            .on('focusout', ({ within }) => (pendingReason === null || within ? undefined : Dismissed.DismissedConfirmation()))
                            .forward((node) => (node.elementAttrs['aria-modal'] === 'true' || 'data-menu-popup' in node.elementAttrs ? node.onMount(KeyScope({ scope: p.id('keys'), active: isOpen, exclusive: true })) : node)),
                    ),
                    dismissalStatus: p.part('output', (b) =>
                        b
                            .ref(StatusRef)
                            .attr('tabindex', '-1')
                            .children(text === undefined ? undefined : new Html.Element<never>('span').key(`${refusals}`).attr('data-presence', 'added').children(text)),
                    ),
                }),
            });
        },
    });

const popup = Object.assign(component, { fields });

// --- [EXPORTS] -------------------------------------------------------------------------

export { popup };
