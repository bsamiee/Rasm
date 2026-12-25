import { InputText } from '@rasm/web-ui/input/text';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { Redacted, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';

// --- [TYPES] ---------------------------------------------------------------------------

const Message = UiSchema.TaggedEnum({ Updated: { value: Schema.String }, Committed: { value: Schema.String }, Cleared: {}, Accepted: { text: Schema.String, complete: Schema.Boolean }, Dismissed: {} });

const states = ['email', 'uncontrolled', 'search', 'password', 'code', 'completed', 'notes'] as const;

// --- [FIXTURES] ------------------------------------------------------------------------

const Board = Html.component({
    name: 'TextBoard',
    props: Schema.Struct({ kind: Schema.Literals(states) }),
    model: Schema.Struct({ value: Schema.String, suggestion: Schema.String, log: Schema.Array(Schema.String) }),
    message: Message,
    reads: { locale: { provider: LocaleProvider, optional: true } },
}).make({
    init: ({ props: { kind } }) => ({ value: '', suggestion: kind === 'completed' ? ' floor plan' : '', log: [] }),
    update: {
        Updated: ($, { value }) => $.evolve({ value }),
        Committed: ($, { value }) => $.evolve({ value, log: [...$.model.log, value] }),
        Cleared: ($) => $.evolve({ value: '', log: [...$.model.log, 'cleared'] }),
        Accepted: ($, { text, complete }) => $.set({ value: text, suggestion: complete ? '' : $.model.suggestion.slice(text.length - $.model.value.length), log: [...$.model.log, complete ? 'whole' : 'word'] }),
        Dismissed: ($) => $.evolve({ suggestion: '', log: [...$.model.log, 'dismissed'] }),
    },
    view: (h, { value, suggestion, log }) => {
        const label = 'Title';
        const updates = { onUpdate: (next: string) => Message.Updated({ value: next }) };
        const commits = { onCommit: (next: string) => Message.Committed({ value: next }) };
        const secret = { value: Redacted.make(value), onUpdate: (next: Redacted.Redacted) => Message.Updated({ value: Redacted.value(next) }), onCommit: (next: Redacted.Redacted) => Message.Committed({ value: Redacted.value(next) }) };
        const fields = {
            email: () => InputText(h, { label, type: 'email', value, ...updates, ...commits }),
            uncontrolled: () => InputText(h, { label, value, ...commits }),
            search: () => InputText(h, { label, type: 'search', value, ...updates, onClear: Message.Cleared() }),
            password: () => InputText(h, { label, type: 'password', copies: true, ...secret }),
            code: () => InputText(h, { label, type: 'one-time-code', length: 6, ...secret }),
            completed: () => InputText(h, { label, value, ...updates, completion: { text: suggestion, onAccept: Message.Accepted, onDismiss: Message.Dismissed() } }),
            notes: () => InputText(h, { label, value, rows: 2, ...updates }),
        };
        return h.div.style({ inlineSize: '320px' }).children(fields[h.props.kind](), h.button.attr('type', 'button').children('Next'), h.output.attr('aria-label', 'Value').children(value), h.output.attr('aria-label', 'Reports').children(log.join(' | ')));
    },
});

const Page = Html.component({ name: 'TextPage', props: Schema.Struct({ kind: Schema.Literals(states), locale: Schema.Literals(['en', 'fa']) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => LocaleProvider(h, { props: { locale: new Intl.Locale(h.props.locale) }, view: ({ lang, dir }) => h.main.attrs({ lang, dir }).children(Board(h, { props: { kind: h.props.kind } })) }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TextCases = Case.make(Page, {
    email: { props: { kind: 'email', locale: 'fa' } },
    uncontrolled: { props: { kind: 'uncontrolled', locale: 'en' } },
    search: { props: { kind: 'search', locale: 'fa' } },
    password: { props: { kind: 'password', locale: 'en' } },
    code: { props: { kind: 'code', locale: 'fa' } },
    completed: { props: { kind: 'completed', locale: 'en' } },
    notes: { props: { kind: 'notes', locale: 'en' } },
} as const);

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextCases };
