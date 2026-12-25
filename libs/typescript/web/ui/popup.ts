import { translate } from '@rasm/intl/translate';
import { KeyScope } from '@rasm/web-interaction/keyboard/scope';
import { Schema } from 'effect';
import { Command, type Component, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    { escape: 'Press Escape again to close', again: 'Do that again to close' },
    {
        ar: { escape: 'اضغط Escape مرة أخرى للإغلاق', again: 'كرّر ذلك للإغلاق' },
        fa: { escape: 'برای بستن دوباره Escape را بزنید', again: 'برای بستن همان کار را تکرار کنید' },
    },
);

const confirmationTexts: ReadonlyMap<string, 'escape' | 'again'> = new Map([
    ['escape-key', 'escape'],
    ['outside-press', 'again'],
    ['swipe', 'again'],
    ['close-watcher', 'again'],
]);

// --- [TYPES] ---------------------------------------------------------------------------

const fields = { open: Schema.optional(Schema.Boolean), blocked: Schema.optional(Schema.String), confirmsEscape: Schema.optional(Schema.Boolean) };

const Model = Schema.Struct({ open: Schema.Boolean, confirmingReason: Schema.NullOr(Schema.String), refusalCount: Schema.Int });

const Continued = UiSchema.TaggedEnum({ Continued: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Cue = Html.ref('PopupCue', 'output');

const isContinued = Schema.is(Continued);

const createPopup = <Props extends Schema.Struct.Type<typeof fields>, Event extends { readonly _tag: string; readonly reason?: string }, Parts extends { readonly popup: View.Part<'div', []> }, R, Rcv, Sh>(
    kit: Component.Headless<Omit<NoInfer<Props>, keyof typeof fields> & { readonly open: boolean }, Event, Parts, R, Rcv, Sh>,
    props: Schema.Codec<Props, unknown>,
) =>
    Html.component({
        name: kit.definition.name,
        props,
        model: Model,
        message: Schema.Union([Continued, kit.events]),
        events: kit.events,
        reads: { locale: { provider: LocaleProvider, optional: true } },
        restore: false,
    }).make({
        init: () => ({ open: false, confirmingReason: null, refusalCount: 0 }),
        update: ($, message) => {
            const { open, confirmingReason, refusalCount } = $.model;
            const { open: isOpen = open, blocked, confirmsEscape = false } = $.props;
            const refuse = (reason: string | null) => $.set({ open, confirmingReason: reason, refusalCount: refusalCount + 1 });
            const forwardEvent = (event: Event) => {
                const isClosing = event._tag === 'RequestedClose';
                return $.set({ open: event._tag === 'RequestedOpen' || (open && !isClosing), confirmingReason: isOpen && !isClosing ? confirmingReason : null, refusalCount }).emit(event);
            };
            const handleClose = (event: Event) => {
                const { reason } = event;
                const needsConfirmation = confirmsEscape && reason !== undefined && reason !== confirmingReason && confirmationTexts.has(reason);
                return needsConfirmation ? refuse(reason) : forwardEvent(event);
            };
            const handleEvent = (event: Event) => (event._tag === 'RequestedClose' ? handleClose(event) : forwardEvent(event));
            const handleRequest = (event: Event) => (event._tag === 'RequestedClose' && blocked !== undefined ? refuse(null).run(Command.asNoop(HtmlCommand.Focus.make({ ref: Cue }))) : handleEvent(event));
            return isContinued(message) ? $.set({ open, confirmingReason: null, refusalCount }) : handleRequest(message);
        },
        parts: (p, { open, confirmingReason, refusalCount }) => {
            const { open: isOpen = open, blocked } = p.props;
            const textKey = confirmationTexts.get(confirmingReason ?? '');
            const text = blocked ?? (textKey === undefined ? undefined : texts(p.reads.locale)[textKey]);
            return p.child(kit, {
                props: { ...p.props, open: isOpen },
                onEmit: (event) => event,
                parts: (parts) => ({
                    ...parts,
                    popup: p.part(parts.popup, (b) =>
                        b
                            .on('keydown', ({ key }) => (confirmingReason === null || key === 'Escape' ? undefined : Continued.Continued()))
                            .on('click', () => (confirmingReason === null ? undefined : Continued.Continued()))
                            .on('focusout', ({ within }) => (confirmingReason === null || within ? undefined : Continued.Continued()))
                            .forward((node) => (node.elementAttrs['aria-modal'] === 'true' || 'data-menu-popup' in node.elementAttrs ? node.onMount(KeyScope({ scope: p.id('keys'), active: isOpen, exclusive: true })) : node)),
                    ),
                    cue: p.part('output', (b) => b.ref(Cue).attr('tabindex', '-1').children(text === undefined ? undefined : new Html.Element<never>('span').key(`${refusalCount}`).attr('data-presence', 'added').children(text))),
                }),
            });
        },
    });

const popup = Object.assign(createPopup, { fields });

// --- [EXPORTS] -------------------------------------------------------------------------

export { popup };
