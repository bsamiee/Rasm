import { matchesKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Effect, Function, MutableRef, Redacted, Stream } from 'effect';
import { Mount, Renderer } from 'effect/ui';
import { DirectionProvider, OTPField } from 'effect/ui/kit';
import { decorate } from '#/decorate';
import { InputField } from '#/input/field';
import { LocaleProvider, type Localized } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const digitPattern = '[0-9]';

const decimalDigit = /\p{Nd}/v;

const OneTimeCodeField = decorate(OTPField);

const passwordManagerIgnore = { 'data-1p-ignore': '', 'data-bwignore': '', 'data-lpignore': 'true', 'data-form-type': 'other' };

// --- [TYPES] ---------------------------------------------------------------------------

interface EditingState {
    readonly characters: readonly string[];
    readonly isAllSelected: boolean;
    readonly hasFocus: boolean;
    readonly isInvalid: boolean;
}

interface EditingContext {
    readonly state: EditingState;
    readonly slot: HTMLInputElement;
    readonly slots: readonly HTMLInputElement[];
}

interface EditingResult {
    readonly isHandled?: boolean;
    readonly insertedText?: string | undefined;
    readonly state?: Partial<EditingState>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const toAsciiDigit = (character: string): string => {
    const codePoint = character.codePointAt(0) ?? 0;
    return decimalDigit.test(character) ? `${Array.makeBy(10, (index) => String.fromCodePoint(codePoint - index - 1)).findIndex((lower) => !decimalDigit.test(lower))}` : character;
};

const parseCode = (source: string, { pattern }: HTMLInputElement, length: number): string => {
    const acceptedCharacter = new RegExp(`^${pattern}$`, 'v');
    const text = [...source].map((character) => [character, toAsciiDigit(character), character.toUpperCase(), character.toLowerCase()].find((form) => acceptedCharacter.test(form)) ?? character).join('');
    const candidates = [String.raw`\p{P}*`, String.raw`[^\p{L}\p{N}]*`].flatMap((separator) => text.match(new RegExp(String.raw`(?<!\p{L}|\p{N}\p{P}?)${pattern}(?:${separator}${pattern}){${length - 1}}(?!\p{L}|\p{P}?\p{N})`, 'gv')) ?? []);
    return [...(candidates.find((candidate) => /\p{N}/v.test(candidate)) ?? candidates[0] ?? text)]
        .filter((character) => acceptedCharacter.test(character))
        .slice(0, length)
        .join('');
};

const handleKeydown = (event: KeyboardEvent, { state, slot }: EditingContext): EditingResult => {
    const isDeletion = state.isAllSelected && /^(?:Backspace|Delete)$/v.test(event.key);
    const isSelectAll = matchesKeyboardEvent(event, 'Mod+A');
    (event.isComposing ? undefined : slot)?.select();
    return { isHandled: isSelectAll || isDeletion, insertedText: isDeletion ? '' : undefined, state: isSelectAll || /^(?:Arrow|End|Home)/v.test(event.key) ? { isAllSelected: isSelectAll } : {} };
};

const handleCopy = ({ type, clipboardData }: ClipboardEvent, { state: { isAllSelected, characters } }: EditingContext): EditingResult => {
    (isAllSelected ? clipboardData : null)?.setData('text/plain', characters.join(''));
    return { isHandled: isAllSelected, insertedText: isAllSelected && type === 'cut' ? '' : undefined };
};

const handlePaste = ({ isTrusted, clipboardData }: ClipboardEvent, { slot, slots }: EditingContext): EditingResult => {
    const text = parseCode(clipboardData?.getData('text/plain') ?? '', slot, slots.length);
    return { isHandled: isTrusted, insertedText: isTrusted && text !== '' ? text : undefined };
};

const handleInput = (event: Event, { state: { isAllSelected, characters }, slot, slots }: EditingContext): EditingResult => {
    const { value } = slot;
    const text = parseCode(value, slot, slots.length);
    const isComposing = event instanceof InputEvent && event.isComposing && !/android/iv.test(navigator.userAgent);
    const isHandled = !isComposing && (isAllSelected || (value !== '' && [...text].length !== 1));
    const isUnchanged = !isAllSelected && text === characters.join('');
    (isComposing ? undefined : slot)?.setRangeText(isHandled ? (characters[slots.indexOf(slot)] ?? '') : text, 0, value.length, 'select');
    return { isHandled, insertedText: isHandled && !isUnchanged && (text !== '' || value === '') ? text : undefined };
};

const handleMousedown = ({ button, detail }: MouseEvent): EditingResult => ({ state: button === 0 ? { hasFocus: true, isAllSelected: detail > 1 } : {} });

const handleFocusin = (_: Event, { state: { hasFocus, characters }, slots }: EditingContext): EditingResult => ({ state: hasFocus ? {} : { hasFocus: true, isAllSelected: characters.length === slots.length } });

const handleFocusout = ({ relatedTarget }: FocusEvent, { slot, slots }: EditingContext): EditingResult => ({ state: slot.ownerDocument.activeElement === slot || slots.some((other) => other === relatedTarget) ? {} : { hasFocus: false, isAllSelected: false } });

const dispatchPaste = (slot: Element, text: string): void => {
    const clipboardData = new DataTransfer();
    clipboardData.setData('text/plain', text);
    slot.dispatchEvent(Object.assign(new Event('paste', { bubbles: true, cancelable: true }), { clipboardData }));
};

const CodeEditing = Mount.makeStream('InputOneTimeCodeEditing', {}, (root: HTMLElement) =>
    Stream.callback<never>(() =>
        Effect.gen(function* () {
            const signal = yield* Effect.abortSignal;
            const stateRef = MutableRef.make<EditingState>({ characters: [], isAllSelected: false, hasFocus: false, isInvalid: false });
            const getSlots = () => [...root.querySelectorAll<HTMLInputElement>('input:not([aria-hidden])')];
            const updateState = (changes: Partial<EditingState>): void => {
                const { isAllSelected } = MutableRef.updateAndGet(stateRef, (state) => ({ ...state, ...changes }));
                getSlots().forEach((slot) => {
                    slot.toggleAttribute('data-selected', isAllSelected);
                });
            };
            const replaceCode = (text: string): void => {
                const slots = getSlots();
                const hiddenInput = root.querySelector<HTMLInputElement>('input[aria-hidden]');
                const incompleteInput = [...text].length < slots.length ? hiddenInput : null;
                updateState({ isAllSelected: false, characters: [...text] });
                incompleteInput?.setRangeText(text, 0, incompleteInput.value.length);
                incompleteInput?.dispatchEvent(new InputEvent('input', { bubbles: true }));
                hiddenInput?.dispatchEvent(new FocusEvent('focus'));
                (text === '' ? [] : slots.slice(0, 1)).forEach((slot) => dispatchPaste(slot, text));
            };
            const insertText = (slot: HTMLInputElement, text: string): void => (MutableRef.get(stateRef).isAllSelected || [...text].length === getSlots().length ? replaceCode(text) : dispatchPaste(slot, text));
            const listen = <Type extends keyof HTMLElementEventMap>(type: Type, handle: (event: HTMLElementEventMap[Type], context: EditingContext) => EditingResult): void => {
                root.ownerDocument.addEventListener(
                    type,
                    (event) => {
                        const slots = getSlots();
                        const slot = slots.find((element) => element === event.target);
                        const { isHandled = false, insertedText, state = {} } = slot === undefined ? {} : handle(event, { state: MutableRef.get(stateRef), slot, slots });
                        const handledEvent = isHandled ? event : undefined;
                        handledEvent?.preventDefault();
                        handledEvent?.stopImmediatePropagation();
                        updateState(state);
                        if (slot?.readOnly === false && insertedText !== undefined) insertText(slot, insertedText);
                    },
                    { capture: true, signal },
                );
            };
            const syncState = (): void => {
                const slots = getSlots();
                const previous = MutableRef.get(stateRef);
                const characters = slots.map(({ value }) => value).filter((character) => character !== '');
                const isInvalid = slots.some(({ ariaInvalid, readOnly }) => ariaInvalid === 'true' && !readOnly);
                const isNewlyInvalid = isInvalid && !previous.isInvalid && previous.hasFocus && characters.length === slots.length;
                updateState({ characters, isInvalid, isAllSelected: isNewlyInvalid || (previous.isAllSelected && characters.join('') === previous.characters.join('')) });
            };
            listen('keydown', handleKeydown);
            listen('copy', handleCopy);
            listen('cut', handleCopy);
            listen('paste', handlePaste);
            listen('input', handleInput);
            listen('mousedown', handleMousedown);
            listen('focusin', handleFocusin);
            listen('focusout', handleFocusout);
            yield* Renderer.onFlush({ after: syncState });
            syncState();
        }),
    ),
);

const InputOneTimeCode = <Msg, R = never>(h: Localized<Msg>, { value, onUpdate, onCommit, length, groupEvery = length, accept = digitPattern, ...options }: InputField<Redacted.Redacted, Msg, R> & { readonly length: number; readonly groupEvery?: number | undefined; readonly accept?: string | undefined }) => {
    const code = value ?? Redacted.make('');
    const { position } = LocaleProvider.text(h.reads.locale);
    const groups = Array.chunksOf(Array.makeBy(length, Function.identity), groupEvery);
    return InputField(h, { ...options, named: 'legend', filled: Redacted.value(code) !== '' }, (field) =>
        DirectionProvider(h, {
            props: { direction: 'ltr' },
            view: () =>
                OneTimeCodeField(h, {
                    props: { value: code, length, validationType: accept === digitPattern ? 'numeric' : 'none', required: options.required, disabled: field.disabled, readOnly: options.busy },
                    onEmit: { Updated: (event) => onUpdate?.(event.value), Completed: (event) => onCommit?.(event.value), Rejected: () => undefined },
                    view: (parts) =>
                        parts
                            .root(field.group(h.div.attrs({ dir: 'ltr', 'data-size': options.size ?? 'l' })))
                            .onMount(CodeEditing())
                            .children(
                                groups.map((group) =>
                                    decorate(h.span, 'group').children(
                                        group.map((index) =>
                                            parts.input({ element: decorate(field.member(h.input), 'inputGroup').attrs({ 'aria-label': `${options.label} ${position({ position: index + 1, count: length })}`, autocapitalize: 'none', ...(index !== 0 && passwordManagerIgnore) }), index }).attr('pattern', accept),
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
