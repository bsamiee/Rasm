import { matchesKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Effect, Function, MutableRef, Option, Redacted, UndefinedOr } from 'effect';
import { Mount, Renderer } from 'effect/ui';
import { DirectionProvider, OTPField } from 'effect/ui/kit';
import { InputField } from '#/input/field';
import { parseCode } from '#/input/parse-code';
import { Localized } from '#/localized';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const passwordManagerIgnore = { 'data-1p-ignore': '', 'data-bwignore': '', 'data-lpignore': 'true', 'data-form-type': 'other' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const OneTimeCodeField = Part(OTPField);

const dispatchPaste = (slot: Element, text: string): void => {
    const clipboardData = new DataTransfer();
    clipboardData.setData('text/plain', text);
    slot.dispatchEvent(Object.assign(new Event('paste', { bubbles: true, cancelable: true }), { clipboardData }));
};

const CodeEditing = Mount.make('InputOneTimeCodeEditing', {}, (root: HTMLElement) =>
    Effect.gen(function* () {
        const signal = yield* Effect.abortSignal;
        const state = MutableRef.make({ slots: Array.empty<HTMLInputElement>(), characters: Array.empty<string>(), isAllSelected: false, hasFocus: false, isInvalid: false });
        const update = (changes: Partial<typeof state.current>) => {
            const { isAllSelected, slots } = MutableRef.updateAndGet(state, (previous) => ({ ...previous, ...changes }));
            slots.forEach((slot) => {
                slot.toggleAttribute('data-selected', isAllSelected);
            });
        };
        const sync = () => {
            const previous = MutableRef.get(state);
            const slots = [...root.querySelectorAll<HTMLInputElement>('input:not([aria-hidden])')];
            const characters = slots.map(({ value }) => value).filter((character) => character !== '');
            const isInvalid = slots.some(({ ariaInvalid, readOnly }) => ariaInvalid === 'true' && !readOnly);
            const refused = isInvalid && !previous.isInvalid && previous.hasFocus && characters.length === slots.length;
            update({ slots, characters, isInvalid, isAllSelected: refused || (previous.isAllSelected && characters.join('') === previous.characters.join('')) });
        };
        const replaceCode = (slots: readonly HTMLInputElement[], text: string, characters: string[]) => {
            const hidden = root.querySelector<HTMLInputElement>('input[aria-hidden]');
            const incomplete = characters.length < slots.length ? hidden : null;
            update({ isAllSelected: false, characters });
            incomplete?.setRangeText(text, 0, incomplete.value.length);
            incomplete?.dispatchEvent(new InputEvent('input', { bubbles: true }));
            hidden?.dispatchEvent(new FocusEvent('focus'));
            return text === '' ? undefined : slots[0];
        };
        const listen = <K extends keyof DocumentEventMap>(type: K, handle: (event: DocumentEventMap[K], slot: HTMLInputElement, current: typeof state.current) => { readonly handled?: boolean; readonly text?: string | undefined; readonly change?: Partial<typeof state.current> | undefined }) =>
            root.ownerDocument.addEventListener(
                type,
                (event) => {
                    const current = MutableRef.get(state);
                    Option.match(
                        Array.findFirst(current.slots, (element) => element === event.target),
                        {
                            onNone: Function.constVoid,
                            onSome: (slot) => {
                                const { handled, text, change } = handle(event, slot, current);
                                const consumed = handled === true ? event : undefined;
                                consumed?.preventDefault();
                                consumed?.stopImmediatePropagation();
                                UndefinedOr.map(change, update);
                                UndefinedOr.map(slot.readOnly ? undefined : text, (value) => {
                                    const characters = [...value];
                                    const { isAllSelected, slots } = MutableRef.get(state);
                                    const target = isAllSelected || characters.length === slots.length ? replaceCode(slots, value, characters) : slot;
                                    UndefinedOr.map(target, (input) => {
                                        dispatchPaste(input, value);
                                    });
                                });
                            },
                        },
                    );
                },
                { capture: true, signal },
            );
        listen('keydown', (event, slot, { isAllSelected }) => {
            const deletion = isAllSelected && /^(?:Backspace|Delete)$/v.test(event.key);
            const all = matchesKeyboardEvent(event, 'Mod+A');
            (event.isComposing ? undefined : slot)?.select();
            return { handled: all || deletion, text: deletion ? '' : undefined, change: all || /^(?:Arrow|End|Home)/v.test(event.key) ? { isAllSelected: all } : undefined };
        });
        (['cut', 'copy'] as const).forEach((type) =>
            listen(type, ({ clipboardData }, _, { isAllSelected, characters }) => {
                (isAllSelected ? clipboardData : null)?.setData('text/plain', characters.join(''));
                return { handled: isAllSelected, text: isAllSelected && type === 'cut' ? '' : undefined };
            }),
        );
        listen('paste', ({ isTrusted, clipboardData }, slot, { slots }) => {
            const code = parseCode(clipboardData?.getData('text/plain') ?? '', { length: slots.length, accept: slot.pattern, extract: true });
            return { handled: isTrusted, text: isTrusted && code !== '' ? code : undefined };
        });
        listen('input', (event, slot, { slots, characters, isAllSelected }) => {
            const { value } = slot;
            const text = parseCode(value, { length: slots.length, accept: slot.pattern, extract: true });
            const composing = event instanceof InputEvent && event.isComposing && !/android/iv.test(navigator.userAgent);
            const handled = !composing && (isAllSelected || (value !== '' && [...text].length !== 1));
            (composing ? undefined : slot)?.setRangeText(handled ? (characters[slots.indexOf(slot)] ?? '') : text, 0, value.length, 'select');
            return { handled, text: handled && (isAllSelected || text !== characters.join('')) && (text !== '' || value === '') ? text : undefined };
        });
        listen('mousedown', ({ button, detail }) => ({ change: button === 0 ? { hasFocus: true, isAllSelected: detail > 1 } : undefined }));
        listen('focusin', (_, _slot, { hasFocus, characters, slots }) => ({ change: hasFocus ? undefined : { hasFocus: true, isAllSelected: characters.length === slots.length } }));
        listen('focusout', ({ relatedTarget }, slot, { slots }) => ({ change: slot.ownerDocument.activeElement === slot || slots.some((other) => other === relatedTarget) ? undefined : { hasFocus: false, isAllSelected: false } }));
        yield* Renderer.onFlush({ after: sync });
        sync();
        return yield* Effect.never;
    }).pipe(Effect.scoped),
);

const InputOneTimeCode = <Msg, R = never>(h: Localized<Msg>, { value, onUpdate, onCommit, length, groupEvery = length, accept = parseCode.digits, ...options }: InputField<Redacted.Redacted, Msg, R> & { readonly length: number; readonly groupEvery?: number | undefined; readonly accept?: string | undefined }) => {
    const code = value ?? Redacted.make('');
    const { position } = Localized.text(h.reads.locale);
    const groups = Array.chunksOf(Array.makeBy(length, Function.identity), groupEvery);
    return InputField(h, { ...options, labelElement: 'legend', filled: Redacted.value(code) !== '' }, (field) =>
        DirectionProvider(h, {
            props: { direction: 'ltr' },
            view: () =>
                OneTimeCodeField(h, {
                    props: { value: code, length, validationType: accept === parseCode.digits ? 'numeric' : 'none', required: options.required, disabled: field.disabled, readOnly: options.busy },
                    onEmit: { Updated: (event) => onUpdate?.(event.value), Completed: (event) => onCommit?.(event.value), Rejected: () => undefined },
                    view: (parts) =>
                        parts
                            .root(field.group(h.div.attrs({ dir: 'ltr', 'data-size': options.size ?? 'l' })))
                            .onMount(CodeEditing())
                            .children(
                                groups.map((group) =>
                                    Part(h.span, 'group').children(
                                        group.map((index) =>
                                            parts.input({ element: Part(field.member(h.input), 'inputGroup').attrs({ 'aria-label': `${options.label} ${position({ position: index + 1, count: length })}`, autocapitalize: 'none', ...(index !== 0 && passwordManagerIgnore) }), index }).attr('pattern', accept),
                                        ),
                                    ),
                                ),
                            ),
                }),
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputOneTimeCode };
