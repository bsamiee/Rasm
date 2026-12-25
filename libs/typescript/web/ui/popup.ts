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

const notices: ReadonlyMap<string, 'escape' | 'again'> = new Map([
    ['escape-key', 'escape'],
    ['outside-press', 'again'],
    ['swipe', 'again'],
    ['close-watcher', 'again'],
]);

// --- [TYPES] ---------------------------------------------------------------------------

const fields = { open: Schema.optional(Schema.Boolean), blocked: Schema.optional(Schema.String), confirmsEscape: Schema.optional(Schema.Boolean) };

const Model = Schema.Struct({ open: Schema.Boolean, asked: Schema.NullOr(Schema.String), refusals: Schema.Int });

const Continued = UiSchema.TaggedEnum({ Continued: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const Cue = Html.ref('PopupCue', 'output');

const isContinued = Schema.is(Continued);

const component = <Props extends Schema.Struct.Type<typeof fields>, Event extends { readonly _tag: string; readonly reason?: string }, Parts extends { readonly popup: View.Part<'div', []> }, R, Rcv, Sh>(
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
        init: () => ({ open: false, asked: null, refusals: 0 }),
        update: ($, message) => {
            const { open, asked, refusals } = $.model;
            const { open: shown = open, blocked, confirmsEscape = false } = $.props;
            const refuse = (reason: string | null) => $.set({ open, asked: reason, refusals: refusals + 1 });
            const pass = (event: Event) => {
                const closes = event._tag === 'RequestedClose';
                return $.set({ open: event._tag === 'RequestedOpen' || (open && !closes), asked: shown && !closes ? asked : null, refusals }).emit(event);
            };
            const close = (event: Event) => {
                const { reason } = event;
                const strays = confirmsEscape && reason !== undefined && reason !== asked && notices.has(reason);
                return strays ? refuse(reason) : pass(event);
            };
            const respond = (event: Event) => (event._tag === 'RequestedClose' ? close(event) : pass(event));
            const answer = (event: Event) => (event._tag === 'RequestedClose' && blocked !== undefined ? refuse(null).run(Command.asNoop(HtmlCommand.Focus.make({ ref: Cue }))) : respond(event));
            return isContinued(message) ? $.set({ open, asked: null, refusals }) : answer(message);
        },
        parts: (p, { open, asked, refusals }) => {
            const { open: shown = open, blocked } = p.props;
            const notice = notices.get(asked ?? '');
            const text = blocked ?? (notice === undefined ? undefined : texts(p.reads.locale)[notice]);
            return p.child(kit, {
                props: { ...p.props, open: shown },
                onEmit: (event) => event,
                parts: (parts) => ({
                    ...parts,
                    popup: p.part(parts.popup, (b) =>
                        b
                            .on('keydown', ({ key }) => (asked === null || key === 'Escape' ? undefined : Continued.Continued()))
                            .on('click', () => (asked === null ? undefined : Continued.Continued()))
                            .on('focusout', ({ within }) => (asked === null || within ? undefined : Continued.Continued()))
                            .forward((node) => (node.elementAttrs['aria-modal'] === 'true' || 'data-menu-popup' in node.elementAttrs ? node.onMount(KeyScope({ scope: p.id('keys'), active: shown, exclusive: true })) : node)),
                    ),
                    cue: p.part('output', (b) => b.ref(Cue).attr('tabindex', '-1').children(text === undefined ? undefined : new Html.Element<never>('span').key(`${refusals}`).attr('data-presence', 'added').children(text))),
                }),
            });
        },
    });

const popup = Object.assign(component, { fields });

// --- [EXPORTS] -------------------------------------------------------------------------

export { popup };
