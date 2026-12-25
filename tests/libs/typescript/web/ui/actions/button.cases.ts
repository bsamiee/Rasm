import { ActionButton } from '@rasm/web-ui/actions/button';
import { Announcer } from '@rasm/web-ui/announcer';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Duration, Effect, MutableRef, Schema } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Ran: { action: Schema.String } });

// --- [FIXTURES] ------------------------------------------------------------------------

const uploads = MutableRef.make(0);

const upload = Effect.andThen(
    Effect.sleep('1500 millis'),
    Effect.sync(() => `Uploaded ${MutableRef.incrementAndGet(uploads)}`),
);

const failAfterDelay = Effect.andThen(Effect.sleep('50 millis'), Effect.fail('The server is away'));

const Buttons = Html.component({ name: 'Buttons', props: Schema.Struct({ language: Schema.optionalKey(Schema.String) }), model: Schema.Struct({ done: Schema.Array(Schema.String) }), message: Message }).make({
    init: () => ({ done: [] }),
    update: { Ran: ($, { action }) => $.evolve({ done: (current) => [...current, action] }) },
    view: (h, { done }) =>
        LocaleProvider(h, {
            props: { locale: new Intl.Locale(h.props.language ?? 'en') },
            view: (region) =>
                h.main
                    .attrs(region)
                    .children(
                        Announcer(h, {}),
                        ActionButton(h, { label: 'Save', description: 'Keeps a copy', message: Message.Ran({ action: 'saved' }) }),
                        ActionButton(h, { label: 'Send', disabled: 'Choose a file first', message: Message.Ran({ action: 'sent' }) }),
                        ActionButton(h, { label: 'Bold', checked: done.length % 2 === 1, message: Message.Ran({ action: 'bold' }) }),
                        ActionButton(h, { label: 'Close', leading: h.span.attr('aria-hidden', 'true').children('×'), shape: 'square', message: Message.Ran({ action: 'closed' }) }),
                        ActionButton(h, { label: 'Help', href: '#help' }),
                        ActionButton(h, { label: 'Invoices', href: '#invoices', disabled: 'Sign in first' }),
                        ActionButton(h, { id: 'upload', label: 'Upload', effect: upload }),
                        ActionButton(h, { id: 'upload', label: 'Upload again', effect: upload }),
                        ActionButton(h, { id: 'refuse', label: 'Publish', effect: failAfterDelay }),
                        ActionButton(h, { label: 'Delete', tone: 'danger', message: Message.Ran({ action: 'deleted' }), hold: { for: Duration.millis(400), instead: Message.Ran({ action: 'asked' }) } }),
                        h.output.attr('aria-label', 'Done').children(done.join(' ')),
                    ),
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const ButtonCases = Case.make(Buttons, { english: { layer: AtomRegistry.layer }, persian: { props: { language: 'fa' }, layer: AtomRegistry.layer } });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ButtonCases };
