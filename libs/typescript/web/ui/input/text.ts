import { translate } from '@rasm/intl/translate';
import { Array, Effect, flow, Redacted, Schema } from 'effect';
import { Command, UiSchema } from 'effect/ui';
import { Html, HtmlCommand } from 'effect/ui/html';
import { Check, Copy, Eye, EyeOff, X } from 'lucide';
import { decorate } from '#/decorate';
import { Icon } from '#/display/icon';
import { InputField } from '#/input/field';
import { LocaleProvider, type Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const identifierAttributes = { dir: 'ltr', spellcheck: false, autocorrect: false, autocapitalize: 'none' } as const;

const attributesByType = {
    text: { type: 'text' },
    search: { type: 'search', autocomplete: 'off', enterkeyhint: 'search' },
    email: { type: 'email', autocomplete: 'email', ...identifierAttributes },
    url: { type: 'url', autocomplete: 'url', ...identifierAttributes },
    tel: { type: 'tel', autocomplete: 'tel', ...identifierAttributes },
    password: { type: 'password', autocomplete: 'current-password', ...identifierAttributes },
    'one-time-code': { type: 'text', autocomplete: 'one-time-code', ...identifierAttributes },
} as const;

const InputRef = Html.ref('InputTextInput', 'input');

const AreaRef = Html.ref('InputTextArea', 'textarea');

const digits = '[0-9]';

const nextWord = /^\s*\S+/v;

const texts = translate(
    'en',
    { clear: 'Clear', show: 'Show', copy: 'Copy', copied: 'Copied', suggestion: (text: string) => `Suggestion: ${text}. Tab accepts it, Escape dismisses it.` },
    {
        ar: { clear: 'مسح', show: 'إظهار', copy: 'نسخ', copied: 'تم النسخ', suggestion: (text) => `اقتراح: ${text}. اضغط Tab للقبول وEscape للتجاهل.` },
        fa: { clear: 'پاک کردن', show: 'نمایش', copy: 'رونوشت', copied: 'رونوشت شد', suggestion: (text) => `پیشنهاد: ${text}. برای پذیرش Tab و برای رد کردن Escape را بزنید.` },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Text = Schema.Redacted(Schema.String);

const Events = UiSchema.TaggedEnum({ Updated: { value: Text }, Committed: { value: Text }, Cleared: {}, Accepted: { text: Text, complete: Schema.Boolean }, Dismissed: {} });

const Message = UiSchema.TaggedEnum({ Typed: { value: Text }, Changed: { value: Text }, Left: {}, Cleared: {}, Accepted: { text: Text, complete: Schema.Boolean }, Dismissed: {}, ToggledReveal: {}, Concealed: {}, RequestedCopy: {}, Copied: { copied: Schema.Boolean } });

interface Common {
    readonly placeholder?: string | undefined;
    readonly name?: string | undefined;
    readonly autocomplete?: string | undefined;
    readonly autofocus?: boolean | undefined;
}

interface PlainText<Msg, R = never> extends InputField<string, Msg, R>, Common {
    readonly type?: 'text' | 'email' | 'url' | 'tel' | 'search' | undefined;
    readonly rows?: number | undefined;
    readonly spellcheck?: boolean | undefined;
    readonly autocorrect?: boolean | undefined;
    readonly autocapitalize?: 'none' | 'sentences' | 'words' | 'characters' | undefined;
    readonly completion?: { readonly text: string; readonly onAccept: (completion: { readonly text: string; readonly complete: boolean }) => Msg; readonly onDismiss: Msg } | undefined;
}

interface Password<Msg, R = never> extends InputField<Redacted.Redacted, Msg, R>, Common {
    readonly type: 'password';
    readonly reveal?: boolean | undefined;
    readonly copies?: boolean | undefined;
}

interface Code<Msg, R = never> extends InputField<Redacted.Redacted, Msg, R>, Common {
    readonly type: 'one-time-code';
    readonly length: number;
    readonly accept?: string | undefined;
}

type InputText<Msg, R = never> = PlainText<Msg, R> | Password<Msg, R> | Code<Msg, R>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSecret = <Msg, R>(field: InputText<Msg, R>): field is Password<Msg, R> | Code<Msg, R> => field.type === 'password' || field.type === 'one-time-code';

const isRightToLeft = (text: string): boolean => /^\P{L}*[\p{Script=Arabic}\p{Script=Hebrew}]/v.test(text);

const toAsciiDigit = (character: string): string => {
    const code = character.codePointAt(0) ?? 0;
    return /\p{Nd}/v.test(character) ? `${Array.makeBy(10, (offset) => String.fromCodePoint(code - offset - 1)).findIndex((neighbor) => !/\p{Nd}/v.test(neighbor))}` : character;
};

const parseCode = (text: string, { length, accept = digits }: Pick<Code<never>, 'length' | 'accept'>): string => {
    const pattern = new RegExp(`^${accept}$`, 'v');
    return [...text]
        .flatMap((character) => Array.fromNullishOr([character, toAsciiDigit(character), character.toUpperCase(), character.toLowerCase()].find((form) => pattern.test(form))))
        .slice(0, length)
        .join('');
};

const CopyText = Command.make('InputText.copy', { args: { text: Text } }, ({ text }) => Effect.tryPromise({ try: () => navigator.clipboard.writeText(Redacted.value(text)), catch: () => false }).pipe(Effect.isSuccess));

const Draft = Html.component({
    name: 'InputTextDraft',
    props: Schema.Struct({ value: Text, uncontrolled: Schema.Boolean, clearable: Schema.Boolean, suggestion: Schema.optional(Schema.String), code: Schema.optional(Schema.Struct({ length: Schema.Int, accept: Schema.optional(Schema.String) })) }),
    model: Schema.Struct({ draft: Schema.NullOr(Text), edited: Schema.Boolean, revealed: Schema.Boolean, copied: Schema.Boolean }),
    message: Message,
    events: Events,
    restore: false,
}).make({
    init: () => ({ draft: null, edited: false, revealed: false, copied: false }),
    update: {
        Typed: ($, { value }) => {
            const isComplete = Redacted.value(value).length === $.props.code?.length;
            return $.evolve({ draft: $.props.uncontrolled ? value : null, edited: !isComplete, copied: false }).emit(Events.Updated({ value }), ...(isComplete ? [Events.Committed({ value })] : []));
        },
        Changed: ($, { value }) => $.evolve({ edited: false }).emit(...($.model.edited ? [Events.Committed({ value })] : [])),
        Left: ($) =>
            $.evolve({ draft: null, edited: false, copied: false })
                .emit(...($.model.edited ? [Events.Committed({ value: $.model.draft ?? $.props.value })] : []))
                .run(...($.model.revealed ? [Command.map(HtmlCommand.WaitForPaint.make({}), () => Message.Concealed())] : [])),
        Concealed: ($) => $.evolve({ revealed: false }),
        Cleared: ($) =>
            $.evolve({ draft: null, edited: false })
                .emit(Events.Cleared())
                .run(...[InputRef, AreaRef].map((ref) => Command.asNoop(HtmlCommand.Focus.make({ ref })))),
        Accepted: ($, { text, complete }) => $.evolve({ draft: $.props.uncontrolled ? text : null, edited: true }).emit(Events.Accepted({ text, complete })),
        Dismissed: ($) => $.emit(Events.Dismissed()),
        ToggledReveal: ($) => $.evolve({ revealed: !$.model.revealed }),
        RequestedCopy: ($) => $.run(Command.map(CopyText.make({ text: $.model.draft ?? $.props.value }), (copied) => Message.Copied({ copied }))),
        Copied: ($, { copied }) => $.evolve({ copied }),
    },
    parts: (p, { draft, revealed, copied }) => {
        const { value, clearable, suggestion, code } = p.props;
        const text = Redacted.value(draft ?? value);
        const parse = (input: string) => Redacted.make(code === undefined ? input : parseCode(input, code));
        const acceptSuggestion = (part: string) => Message.Accepted({ text: Redacted.make(`${text}${part}`), complete: part === suggestion });
        const handleKeyDown = ({ key, shift, ctrl, alt, meta, composing, selectionEnd }: Pick<Html.KeyPayload, 'key' | 'shift' | 'ctrl' | 'alt' | 'meta' | 'composing' | 'selectionEnd'>) => {
            const hasSuggestion = suggestion !== undefined && !composing && !shift && !meta;
            const isCaretAtEnd = selectionEnd === null || selectionEnd === text.length;
            const shortcuts = [
                [hasSuggestion && !ctrl && !alt && key === 'Tab', acceptSuggestion(suggestion ?? '')],
                [hasSuggestion && ctrl !== alt && isCaretAtEnd && key === (isRightToLeft(text) ? 'ArrowLeft' : 'ArrowRight'), acceptSuggestion(nextWord.exec(suggestion ?? '')?.[0] ?? '')],
                [hasSuggestion && key === 'Escape', Message.Dismissed()],
                [clearable && !composing && key === 'Escape' && text !== '', Message.Cleared()],
            ] as const;
            return shortcuts.find(([isPressed]) => isPressed)?.[1];
        };
        const handleInput = (payload: { readonly value: string }) => Message.Typed({ value: parse(payload.value) });
        const handleChange = (payload: { readonly value: string }) => Message.Changed({ value: parse(payload.value) });
        const createButton = (message: typeof Message.Type) =>
            p.part('button', (b) =>
                b
                    .attr('type', 'button')
                    .on('mousedown', () => undefined, { preventDefault: 'always' })
                    .on('click', message),
            );
        return {
            text,
            revealed,
            copied,
            controls: p.part('span', (b) => b.on('focusout', ({ within }) => (within ? undefined : Message.Left()))),
            input: p.part('input', (b) => b.ref(InputRef).value(text).on('input', handleInput).on('change', handleChange).on('keydown', handleKeyDown, { preventDefault: true })),
            area: p.part('textarea', (b) => b.ref(AreaRef).value(text).on('input', handleInput).on('change', handleChange).on('keydown', handleKeyDown, { preventDefault: true })),
            suggestion: p.part('span', (b) => b.on('mousedown', () => undefined, { preventDefault: 'always' }).on('click', acceptSuggestion(suggestion ?? ''))),
            clear: createButton(Message.Cleared()),
            reveal: createButton(Message.ToggledReveal()),
            copy: createButton(Message.RequestedCopy()),
        };
    },
});

const InputText = <Msg, R = never>(h: Localized<Msg>, field: InputText<Msg, R>) => {
    const { key, type = 'text', placeholder, name, autocomplete, autofocus = false, busy = false, disabled = false, onClear } = field;
    const textField = isSecret(field) ? undefined : field;
    const { rows, completion, spellcheck, autocorrect, autocapitalize } = textField ?? {};
    const binding = isSecret(field)
        ? { value: field.value ?? Redacted.make(''), onUpdate: field.onUpdate, onCommit: field.onCommit }
        : { value: Redacted.make(field.value ?? ''), onUpdate: field.onUpdate && flow(Redacted.value<string>, field.onUpdate), onCommit: field.onCommit && flow(Redacted.value<string>, field.onCommit) };
    const code = field.type === 'one-time-code' ? { length: field.length, accept: field.accept } : undefined;
    const canReveal = field.type === 'password' && field.reveal !== false;
    const canCopy = field.type === 'password' && field.copies === true;
    const labels = { ...LocaleProvider.text(h.reads.locale), ...texts(h.reads.locale) };
    const isReadOnly = busy || disabled !== false;
    return Draft(h, {
        ...(key !== undefined && { key }),
        props: { value: binding.value, uncontrolled: binding.onUpdate === undefined, clearable: type === 'search' && onClear !== undefined && !isReadOnly, suggestion: isReadOnly || completion?.text === '' ? undefined : completion?.text, code },
        onEmit: { Updated: ({ value }) => binding.onUpdate?.(value), Committed: ({ value }) => binding.onCommit?.(value), Cleared: () => onClear, Accepted: ({ text, complete }) => completion?.onAccept({ text: Redacted.value(text), complete }), Dismissed: () => completion?.onDismiss },
        view: (draft) => {
            const { type: inputType, spellcheck: defaultSpellcheck, autocorrect: defaultAutocorrect, ...defaults } = { spellcheck: undefined, autocorrect: undefined, dir: draft.text === '' ? undefined : 'auto', ...attributesByType[type] };
            const attributes = {
                ...defaults,
                name,
                placeholder,
                autocomplete: autocomplete ?? ('autocomplete' in defaults ? defaults.autocomplete : undefined),
                autofocus: autofocus ? '' : undefined,
                spellcheck: (spellcheck ?? defaultSpellcheck)?.toString(),
                autocorrect: { true: 'on', false: 'off', undefined }[`${autocorrect ?? defaultAutocorrect}`],
                autocapitalize: autocapitalize ?? ('autocapitalize' in defaults ? defaults.autocapitalize : undefined),
                inputmode: code !== undefined && (code.accept ?? digits) === digits ? 'numeric' : undefined,
            };
            const toolButton = (element: ReturnType<typeof draft.clear<Html.H<Msg>['button']>>, icon: Parameters<typeof Icon>[1], label: string, isVisible = true) =>
                isVisible ? decorate(element, 'button', { size: 'xs', variant: 'ghost' }).attrs({ 'aria-label': label, 'data-shape': 'square' }).children(Icon(h, icon)) : undefined;
            return InputField(h, { ...field, key: undefined, labelElement: 'label', hasFrame: true, filled: draft.text !== '' }, (control) => {
                const element =
                    rows === undefined
                        ? draft.input(control.control(h.input)).attrs({ ...attributes, type: draft.revealed ? 'text' : inputType })
                        : draft
                              .area(control.control(h.textarea))
                              .attrs({ ...attributes, rows: `${rows}` })
                              .style({ '--rows': `${rows}` });
                const suggestion = isReadOnly ? '' : (completion?.text ?? '');
                return draft
                    .controls(h.span.key('controls'))
                    .class('part-controls')
                    .children(
                        completion === undefined
                            ? element
                            : h.span
                                  .key('completion')
                                  .class('part-completion')
                                  .children(
                                      element,
                                      suggestion === '' ? undefined : draft.suggestion(h.span.key('suggestion')).attrs({ class: 'part-suggestion', 'aria-hidden': 'true' }).children(suggestion),
                                      h.output.attr('data-visually-hidden', '').children(suggestion === '' ? undefined : labels.suggestion(suggestion)),
                                  ),
                        toolButton(draft.clear(h.button.key('clear')), X, type === 'search' ? labels.clearSearch : labels.clear, onClear !== undefined && draft.text !== '' && !isReadOnly),
                        canReveal ? toolButton(draft.reveal(h.button.key('reveal').attr('aria-pressed', `${draft.revealed}`)), draft.revealed ? EyeOff : Eye, labels.show) : undefined,
                        canCopy ? toolButton(draft.copy(h.button.key('copy')), draft.copied ? Check : Copy, draft.copied ? labels.copied : labels.copy) : undefined,
                    );
            });
        },
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputText };
