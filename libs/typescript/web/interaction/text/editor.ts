import { matchesKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Equal, Option, type Record, Schema, type Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { ClipboardItems } from '#/clipboard-items';
import { isCompositionKey } from '#/keyboard/composition';
import { Editable } from '#/text/editable';
import { TokenText } from '#/text/token-text';
import { TextTrigger } from '#/text/trigger';
import { track } from '#/track';
import { UndoHistory } from '#/undo-history';

// --- [TYPES] ---------------------------------------------------------------------------

const Args = Schema.Struct({
    value: TokenText,
    readOnly: Schema.optional(Schema.Boolean),
    multiline: Schema.optional(Schema.Boolean),
    submitKey: Schema.optional(Schema.Literals(['Enter', 'Mod+Enter'])),
    tokenDeletion: Schema.optional(Schema.Literals(['remove', 'select', 'revert'])),
    triggers: TextTrigger.Rule.pipe(Schema.Array, Schema.optional),
    hasSuggestions: Schema.optional(Schema.Boolean),
    accept: Schema.String.pipe(Schema.Array, Schema.optional),
});

const Located = Schema.Struct({ ...TextTrigger.Match.fields, place: Schema.Struct({ x: Schema.Finite, y: Schema.Finite, height: Schema.Finite }) });

const Event = UiSchema.TaggedEnum({
    Edited: { value: TokenText, selection: TokenText.Span, by: Schema.Literals(['typing', 'deletion', 'transfer', 'history', 'owner']) },
    Selected: { selection: TokenText.Span },
    Matched: { match: Schema.Option(Located) },
    Stepped: { by: Schema.Literals([-1, 1]) },
    Chosen: { match: TextTrigger.Match, keepQuery: Schema.Boolean },
    Submitted: {},
    Received: { items: Schema.Array(ClipboardItems.Item), files: Schema.Array(Schema.instanceOf(File)), selection: TokenText.Span },
});

type Span = typeof TokenText.Span.Type;

interface Draft {
    readonly value: TokenText;
    readonly selection: Span;
}

interface State {
    readonly history: UndoHistory<Draft>;
    readonly sentEdits: Array.NonEmptyReadonlyArray<{ readonly value: TokenText; readonly history: UndoHistory<Draft> }>;
    readonly receivedCount: number;
    readonly ownerChanges: readonly { readonly from: TokenText; readonly to: TokenText }[];
    readonly focused: boolean;
    readonly match: Option.Option<typeof TextTrigger.Match.Type>;
    readonly visibleMatch: Option.Option<typeof Located.Type>;
    readonly dismissedSigns: readonly number[];
    readonly compositionHistory?: UndoHistory<Draft> | undefined;
    readonly compositionEndTime: number;
    readonly draggedSpan?: Span | undefined;
    readonly requestedSelection?: readonly [from: number, to: number] | undefined;
}

type Reply = NonNullable<ReturnType<NonNullable<Parameters<typeof track<typeof Args.Type, State, typeof Event.Type>>[0]['onElapsed']>>>;

interface Cause {
    readonly by: Extract<typeof Event.Type, { readonly _tag: 'Edited' }>['by'];
    readonly time?: number | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const caretAt = (offset: number): Span => ({ start: offset, end: offset });

const isCaret = ({ start, end }: Span): boolean => start === end;

// --- [EDITS]

const mapOffset =
    ({ start, end, inserted }: ReturnType<TokenText['change']>) =>
    (offset: number): number =>
        offset >= end ? offset + inserted.length - (end - start) : Math.min(offset, start + inserted.length);

const matchTrigger = ({ value, selection }: Draft, { triggers = [] }: typeof Args.Type, dismissedSigns: readonly number[]) => (isCaret(selection) ? Option.filter(TextTrigger.match(value.text, selection.end, triggers), ({ start }) => !dismissedSigns.includes(start)) : Option.none());

const withMatch = (state: State, match: State['match'], events: readonly (typeof Event.Type)[] = []) => {
    const isClosing = Option.isNone(match) && Option.isSome(state.visibleMatch);
    return { state: { ...state, match, visibleMatch: isClosing ? Option.none() : state.visibleMatch }, emit: [...events, ...(isClosing ? [Event.Matched({ match: Option.none() })] : [])] };
};

const moveSelection = (state: State, selection: Span, args: typeof Args.Type) => {
    const { history, dismissedSigns } = state;
    const present = { ...history.present, selection };
    const isUnchanged = Equal.equals(selection, history.present.selection);
    const match = Option.filter(matchTrigger(present, args, dismissedSigns), ({ start }) => Option.exists(state.match, (current) => current.start === start));
    return withMatch({ ...state, history: isUnchanged ? history : UndoHistory.replace(history, present) }, match, isUnchanged ? [] : [Event.Selected({ selection })]);
};

const applyHistory = (state: State, history: UndoHistory<Draft>, args: typeof Args.Type, by: Cause['by']) => {
    const { value, selection } = history.present;
    const dismissedSigns = Array.match(state.dismissedSigns, {
        onEmpty: () => state.dismissedSigns,
        onNonEmpty: (signs) => {
            const change = state.history.present.value.change(value);
            return signs.filter((sign) => sign < change.start || sign >= change.end).map(mapOffset(change));
        },
    });
    return withMatch({ ...state, history, dismissedSigns, sentEdits: Array.append(state.sentEdits, { value, history }) }, by === 'history' ? Option.none() : matchTrigger(history.present, args, dismissedSigns), [Event.Edited({ value, selection, by })]);
};

const applyEdit = (state: State, { value: input, selection }: Draft, args: typeof Args.Type, { by, time }: Cause) => {
    const { history, compositionHistory = history } = state;
    const { present: previous } = compositionHistory;
    const insertionStart = previous.selection.start;
    const value = args.multiline === false && input.text.includes('\n') ? TokenText.make({ text: input.text.replaceAll('\n', ' '), tokens: input.tokens }) : input;
    const present = { value, selection };
    const canJoin = by !== 'typing' || !/^\s\S/v.test(value.text.slice(Math.max(0, insertionStart - 1), insertionStart + 1));
    const edited = Equal.equals(value, previous.value) ? UndoHistory.replace(compositionHistory, present) : UndoHistory.commit(compositionHistory, present, { step: time === undefined ? undefined : { kind: by, time }, canJoin });
    return Equal.equals(value, history.present.value) ? moveSelection(state, selection, args) : applyHistory(state, edited, args, by);
};

const replaceSpan = (state: State, base: TokenText, span: Span, inserted: TokenText, args: typeof Args.Type, cause: Cause): Reply => {
    const caret = span.start + inserted.length;
    return { ...applyEdit({ ...state, requestedSelection: [caret, caret] }, { value: base.replace(span, inserted), selection: caretAt(caret) }, args, cause), consume: true };
};

const restoreStep = (state: State, step: typeof UndoHistory.undo, args: typeof Args.Type) => (): Option.Option<Reply> => {
    const history = step(state.history);
    const { start, end } = history.present.selection;
    const restored = history === state.history ? { state } : applyHistory({ ...state, requestedSelection: [start, end] }, history, args, 'history');
    return Option.some({ ...restored, consume: true });
};

const rebase = (present: TokenText, { from, to }: State['ownerChanges'][number]): TokenText => {
    const ownChange = from.change(present);
    const { start, end, inserted } = from.change(to);
    const change = end <= ownChange.start ? 0 : present.length - from.length;
    return end <= ownChange.start || start >= ownChange.end ? present.replace({ start: start + change, end: end + change }, inserted) : to;
};

const applyOwnerChanges = (state: State, args: typeof Args.Type, baseHistory?: UndoHistory<Draft>): Option.Option<Reply> => {
    const { compositionHistory, history, ownerChanges } = state;
    const { value: ownerValue } = args;
    const { value, selection } = history.present;
    const merged = Array.reduce(ownerChanges, value, rebase);
    const change = value.change(merged);
    const compositionChange = compositionHistory?.present.value.change(value);
    const isOutsideComposition = compositionChange !== undefined && (change.end <= compositionChange.start || change.start >= compositionChange.start + compositionChange.inserted.length);
    const mapPosition = mapOffset(change);
    const start = mapPosition(selection.start);
    const end = mapPosition(selection.end);
    const { state: next, emit } = applyEdit({ ...state, ownerChanges: [], compositionHistory: baseHistory, requestedSelection: [start, end] }, { value: merged, selection: { start, end } }, args, { by: 'owner' });
    const isAnswer = Equal.equals(next.history.present.value, ownerValue);
    const events = isAnswer ? emit.map((event) => (Event.guards.Edited(event) ? Event.Selected({ selection: event.selection }) : event)) : emit;
    const sentEdits = isAnswer ? Array.prepend(state.sentEdits.slice(1), { value: ownerValue, history: next.history }) : next.sentEdits;
    return isOutsideComposition ? Option.none() : Option.some({ state: { ...next, compositionHistory: undefined, sentEdits }, emit: events, after: 0 });
};

const reports = (node: HTMLElement, initialArgs: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<() => typeof Event.Type> => {
    const readSelection = (state: State, args: typeof Args.Type) => {
        const { span, needsCorrection, isBackward } = Editable.selectionOf(node);
        return Option.match(state.focused && state.compositionHistory === undefined ? span : Option.none(), {
            onNone: () => ({ state, emit: [] }),
            onSome: (selection) => {
                const { start, end } = selection;
                const range = isBackward ? ([end, start] as const) : ([start, end] as const);
                return moveSelection({ ...state, requestedSelection: needsCorrection ? range : state.requestedSelection }, selection, args);
            },
        });
    };

    const placeMatch = (state: State): Option.Option<Reply> =>
        (state.focused ? state.match : Option.none()).pipe(
            Option.map((match) => {
                const { left, top } = node.getBoundingClientRect();
                const box = Editable.boxOf(node, { start: match.start, end: match.start + match.sign.length });
                return Option.some({ ...match, place: { x: box.left - left, y: box.top - top, height: box.height } });
            }),
            Option.filter((visibleMatch) => !Equal.equals(visibleMatch, state.visibleMatch)),
            Option.map((visibleMatch) => ({ state: { ...state, visibleMatch }, emit: [Event.Matched({ match: visibleMatch })] })),
        );

    const settle = (state: State, args: typeof Args.Type): Reply | undefined =>
        Option.liftPredicate(state, ({ ownerChanges }) => ownerChanges.length > 0).pipe(
            Option.flatMap((outdated) => applyOwnerChanges(outdated, args)),
            Option.orElse(() => placeMatch(state)),
            Option.getOrUndefined,
        );

    const applyAnswer = (state: State, args: typeof Args.Type): Reply | undefined => {
        const { sentEdits, receivedCount } = state;
        const { value } = args;
        const received = sentEdits.slice(0, receivedCount + 1);
        const last = received.at(-1) ?? sentEdits[0];
        const answered = received.findLast((edit) => Equal.equals(edit.value, value));
        const mapPosition = mapOffset(last.value.change(value));
        const { start, end } = last.history.present.selection;
        const history = answered?.history ?? UndoHistory.commit(last.history, { value, selection: { start: mapPosition(start), end: mapPosition(end) } });
        const acknowledged = { ...state, receivedCount: 0, sentEdits: Array.prepend(sentEdits.slice(receivedCount + 1), { value, history }) };
        const outdated = { ...acknowledged, ownerChanges: [...state.ownerChanges, { from: last.value, to: value }] };
        return answered === last ? { state: acknowledged } : Option.getOrElse(applyOwnerChanges(outdated, args, answered?.history), () => ({ state: outdated }));
    };

    const readBack = (state: State, args: typeof Args.Type, cause: Cause) => {
        const value = Editable.read(node);
        const selection = Option.getOrElse(Editable.selectionOf(node).span, () => caretAt(value.length));
        return applyEdit(state, { value, selection }, args, cause);
    };

    // --- [KEYS]

    const stepOverToken = (state: State, isRightward: boolean, isExtending: boolean): Option.Option<Reply> => {
        const { value, selection } = state.history.present;
        const { isBackward } = Editable.selectionOf(node);
        const isForward = isRightward !== node.matches(':dir(rtl)');
        const from = isBackward ? selection.end : selection.start;
        const to = isBackward ? selection.start : selection.end;
        const next = isForward ? to + 1 : to - 1;
        const adjacent = value.slice(Math.min(to, next), Math.max(to, next));
        return adjacent.tokens.length > 0 && (isExtending || isCaret(selection)) ? Option.some({ state: { ...state, requestedSelection: [isExtending ? from : next, next] }, consume: true }) : Option.none();
    };

    const handleKey = (state: State, event: KeyboardEvent, args: typeof Args.Type): Option.Option<Reply> => {
        const { history, dismissedSigns, match } = state;
        const { hasSuggestions = false, multiline = true, submitKey } = args;
        const emitEvent = (message: typeof Event.Type) => () => Option.some({ state, emit: [message], consume: true });
        const reopenMatch = () =>
            Option.map(matchTrigger(history.present, args, []), (reopened) => {
                const opened = { ...state, match: Option.some(reopened), dismissedSigns: dismissedSigns.filter((sign) => sign !== reopened.start) };
                return { ...Option.getOrElse(placeMatch(opened), () => ({ state: opened })), consume: true };
            });
        const dismiss = () => Option.map(match, ({ start }) => ({ ...withMatch({ ...state, dismissedSigns: [...dismissedSigns, start] }, Option.none()), consume: true }));
        const choose = (keepQuery: boolean) => () => Option.map(match, (chosen) => ({ state, emit: [Event.Chosen({ match: chosen, keepQuery })], consume: true }));
        const suggestionBindings = [
            ['ArrowUp', emitEvent(Event.Stepped({ by: -1 }))],
            ['ArrowDown', emitEvent(Event.Stepped({ by: 1 }))],
            ['Enter', choose(false)],
            ['Tab', choose(false)],
            ['Shift+Enter', choose(true)],
            ['Escape', dismiss],
        ] as const;
        const submit = () => Option.some({ state, emit: event.repeat ? [] : [Event.Submitted()], consume: true });
        const submitKeys = multiline ? Array.fromNullishOr(submitKey) : (['Enter', 'Shift+Enter'] as const);
        const bindings = [
            ...(hasSuggestions && Option.isSome(match) ? suggestionBindings : []),
            ...submitKeys.map((chord) => [chord, submit] as const),
            ['Mod+Z', restoreStep(state, UndoHistory.undo, args)],
            ['Mod+Shift+Z', restoreStep(state, UndoHistory.redo, args)],
            ['Mod+Y', restoreStep(state, UndoHistory.redo, args)],
            ['Control+Space', reopenMatch],
            ['ArrowLeft', () => stepOverToken(state, false, false)],
            ['ArrowRight', () => stepOverToken(state, true, false)],
            ['Shift+ArrowLeft', () => stepOverToken(state, false, true)],
            ['Shift+ArrowRight', () => stepOverToken(state, true, true)],
        ] as const;
        const isAvailable = !(event.defaultPrevented || isCompositionKey(event, state.compositionEndTime));
        return Option.flatMap(
            Array.findFirst(isAvailable ? bindings : [], ([chord]) => matchesKeyboardEvent(event, chord)),
            ([, handle]) => handle(),
        );
    };

    // --- [INPUT]

    const deleteTarget = (state: State, target: Span, { inputType, timeStamp }: InputEvent, args: typeof Args.Type): Option.Option<Reply> => {
        const { value, selection } = state.history.present;
        const adjacentSpan = inputType.includes('Backward') ? { start: Math.max(0, target.start - 1), end: target.start } : { start: target.end, end: Math.min(value.length, target.end + 1) };
        const span = isCaret(target) ? adjacentSpan : target;
        const deleted = value.slice(span.start, span.end);
        const replaceWith = (text: string) => replaceSpan(state, value, span, TokenText.of(text), args, { by: 'deletion', time: timeStamp });
        const policies = { remove: () => replaceWith(''), select: (): Reply => ({ state: { ...state, requestedSelection: [span.start, span.end] }, consume: true }), revert: ({ source, label }: typeof TokenText.Token.Type) => replaceWith(source ?? label) };
        const singleToken = deleted.length === 1 && isCaret(selection) ? Array.head(deleted.tokens) : Option.none();
        const reply = Option.match(singleToken, { onNone: () => replaceWith(''), onSome: policies[args.tokenDeletion ?? 'remove'] });
        return deleted.tokens.length > 0 || isCaret(target) ? Option.some(reply) : Option.none();
    };

    const handleInput = (state: State, event: InputEvent, args: typeof Args.Type): Option.Option<Reply> => {
        const { inputType, data, dataTransfer, timeStamp } = event;
        const { value, selection } = state.history.present;
        const target = Option.getOrElse(Editable.targetOf(node, event), () => selection);
        const insert = (text: string, time?: number) => Option.some(replaceSpan(state, value, target, TokenText.of(text), args, { by: 'typing', time }));
        const breakLine = () => (args.multiline === false ? Option.some({ state, emit: [Event.Submitted()], consume: true }) : insert('\n'));
        const handlers: Record.ReadonlyRecord<string, () => Option.Option<Reply>> = { historyUndo: restoreStep(state, UndoHistory.undo, args), historyRedo: restoreStep(state, UndoHistory.redo, args), insertParagraph: breakLine, insertLineBreak: breakLine };
        const replaceTokens = () => (value.slice(target.start, target.end).tokens.length > 0 ? insert(data ?? dataTransfer?.getData('text/plain') ?? '', timeStamp) : Option.none());
        const handle = handlers[inputType] ?? (inputType.startsWith('delete') ? () => deleteTarget(state, target, event, args) : replaceTokens);
        return state.compositionHistory !== undefined || !event.cancelable ? Option.none() : handle();
    };

    // --- [TRANSFER]

    const copySelection = (state: State, data: DataTransfer | null, reply: Reply): Option.Option<Reply> => {
        const { value, selection } = state.history.present;
        const selected = value.slice(selection.start, selection.end);
        return Option.fromNullOr(selected.length === 0 ? null : data).pipe(
            Option.map((transfer) => {
                transfer.setData('text/plain', selected.label);
                transfer.setData('text/html', Editable.toHtml(selected));
                return reply;
            }),
        );
    };

    const insertData = (state: State, data: DataTransfer, base: TokenText, selection: Span, args: typeof Args.Type): Reply => {
        const { accept = [] } = args;
        const { types } = data;
        const items = ClipboardItems.read(data);
        const files = Array.fromIterable(data.files);
        const hasImage = files.length > 0 && accept.includes('Files') && !(types.includes('text/html') && types.includes('text/plain'));
        const contents = items.map((item) => Option.match(Editable.fromHtml(item['text/html'] ?? ''), { onNone: () => [item['text/plain'] ?? ''], onSome: ({ parts }) => parts }));
        const inserted = TokenText.of(...Array.intersperse(contents, ['\n']).flat());
        const insert = () => (inserted.length === 0 ? { state, consume: true } : replaceSpan(state, base, selection, inserted, args, { by: 'transfer' }));
        return hasImage || items.some((item) => accept.some((type) => type in item)) ? { state, emit: [Event.Received({ items, files, selection })], consume: true } : insert();
    };

    const dropData = (state: State, { dataTransfer, clientX, clientY, ctrlKey, altKey }: DragEvent, args: typeof Args.Type): Option.Option<Reply> => {
        const { value } = state.history.present;
        const source = (ctrlKey || altKey ? undefined : state.draggedSpan) ?? caretAt(0);
        const position = Option.getOrElse(Editable.offsetAt(node, clientX, clientY), () => value.length);
        const rest = value.replace(source, TokenText.of());
        const target = caretAt(mapOffset({ ...source, inserted: TokenText.of() })(position));
        const isOutside = position <= source.start || position >= source.end;
        return Option.map(Option.fromNullOr(dataTransfer), (data) => (isOutside ? insertData(state, data, rest, target, args) : { state, consume: true }));
    };

    const whenEditable =
        <E>(handle: (state: State, event: E, args: typeof Args.Type) => Option.Option<Reply>, isReading = false) =>
        (state: State, event: E, args: typeof Args.Type): Reply | undefined => {
            const selected = readSelection(state, args);
            return Option.match(args.readOnly === true && !isReading ? Option.none() : handle(selected.state, event, args), {
                onNone: () => (selected.emit.length === 0 && selected.state.requestedSelection === state.requestedSelection ? undefined : selected),
                onSome: (reply) => ({ ...reply, emit: [...selected.emit, ...(reply.emit ?? [])] }),
            });
        };

    const initial = UndoHistory.start({ value: initialArgs.value, selection: caretAt(initialArgs.value.length) });

    return track.reports<typeof Args.Type, State, typeof Event.Type>(
        {
            initial: { history: initial, sentEdits: [{ value: initialArgs.value, history: initial }], receivedCount: 0, ownerChanges: [], focused: node.matches(':focus'), match: Option.none(), visibleMatch: Option.none(), dismissedSigns: [], compositionEndTime: -Infinity },
            listeners: [
                [
                    node,
                    {
                        keydown: whenEditable(handleKey),
                        beforeinput: whenEditable(handleInput),
                        input: (state, event, args) => (event instanceof InputEvent ? readBack(state, args, { by: event.inputType.startsWith('delete') ? 'deletion' : 'typing', time: event.timeStamp }) : undefined),
                        compositionstart: (state) => ({ state: { ...state, compositionHistory: state.history } }),
                        compositionend: (state, { timeStamp }, args) => {
                            const { state: edited, emit } = readBack(state, args, { by: 'typing', time: timeStamp });
                            return { state: { ...edited, compositionHistory: undefined, compositionEndTime: timeStamp }, emit, after: 0 };
                        },
                        copy: whenEditable((state, { clipboardData }) => copySelection(state, clipboardData, { state, consume: true }), true),
                        cut: whenEditable((state, { clipboardData }, args) => copySelection(state, clipboardData, replaceSpan(state, state.history.present.value, state.history.present.selection, TokenText.of(), args, { by: 'transfer' }))),
                        paste: whenEditable((state, { clipboardData }, args) => Option.map(Option.fromNullOr(clipboardData), (data) => insertData(state, data, state.history.present.value, state.history.present.selection, args))),
                        dragstart: whenEditable((state, { dataTransfer }) => copySelection(state, dataTransfer, { state: { ...state, draggedSpan: state.history.present.selection } }), true),
                        dragend: (state) => ({ state: { ...state, draggedSpan: undefined } }),
                        drop: whenEditable(dropData),
                        focus: (state) => {
                            const { value, selection } = state.history.present;
                            const pressed = node.matches(':active') && value.length > 0;
                            return { state: { ...state, focused: true, requestedSelection: pressed ? state.requestedSelection : [selection.start, selection.end] }, after: 0 };
                        },
                        blur: (state) => withMatch({ ...state, focused: false, dismissedSigns: [], history: UndoHistory.replace(state.history, state.history.present) }, Option.none()),
                    },
                    { capture: true },
                ],
                [node.ownerDocument, { selectionchange: (state, _, args) => readSelection(state, args) }],
            ],
            onElapsed: settle,
            onFlush: settle,
            onTaken: (state, event) => {
                const { sentEdits, receivedCount } = state;
                const accepted = () => ({ ...state, receivedCount: 0, sentEdits: Array.prepend(sentEdits.slice(receivedCount + 1), sentEdits[receivedCount] ?? sentEdits[0]) });
                return Event.matchOrElse(event, { Edited: () => ({ ...state, receivedCount: receivedCount + 1 }), Submitted: accepted, Chosen: accepted, Received: accepted }, () => state);
            },
            onAnswer: applyAnswer,
            draw: ({ history: { present }, compositionHistory, focused, requestedSelection }, before, { readOnly = false, multiline = true }) => {
                const { value, selection } = present;
                const redrawnSelection = compositionHistory === undefined && Editable.render(node, value) ? [[selection.start, selection.end] as const] : [];
                const selections = requestedSelection === before.requestedSelection ? redrawnSelection : Array.fromNullishOr(requestedSelection);
                const scrollResets = before.focused && !focused && !multiline ? [0] : [];
                node.setAttribute('contenteditable', readOnly ? 'false' : 'plaintext-only');
                node.toggleAttribute('data-empty', value.length === 0);
                Editable.mark(node, selection);
                scrollResets.forEach((start) => {
                    node.scrollTo({ left: start });
                });
                (node.matches(':focus') ? selections : []).forEach((points) => {
                    Editable.select(node, points);
                });
            },
        },
        initialArgs,
        changes,
    );
};

const mount = Mount.makeStream('TextEditor', { args: Args }, reports);

const TextEditor = Object.assign((args: typeof Args.Type) => Mount.map(mount(args), (report) => report()), { Args, Event });

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextEditor };
