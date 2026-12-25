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
    Chosen: { keepQuery: Schema.Boolean },
    Submitted: {},
    Received: { items: Schema.Array(ClipboardItems.Item), files: Schema.Array(Schema.instanceOf(File)), selection: TokenText.Span },
});

type Given = typeof Args.Type;

type Span = typeof TokenText.Span.Type;

interface Draft {
    readonly value: TokenText;
    readonly selection: Span;
}

interface Held {
    readonly history: UndoHistory<Draft>;
    readonly reported: Array.NonEmptyReadonlyArray<{ readonly value: TokenText; readonly history: UndoHistory<Draft> }>;
    readonly taken: number;
    readonly pending: readonly { readonly from: TokenText; readonly to: TokenText }[];
    readonly focused: boolean;
    readonly match: Option.Option<typeof TextTrigger.Match.Type>;
    readonly shown: Option.Option<typeof Located.Type>;
    readonly dismissed: readonly number[];
    readonly composing?: UndoHistory<Draft> | undefined;
    readonly composed: number;
    readonly dragged?: Span | undefined;
    readonly select?: readonly [from: number, to: number] | undefined;
}

type Reply = NonNullable<ReturnType<NonNullable<Parameters<typeof track<Given, Held, typeof Event.Type>>[0]['onElapsed']>>>;

interface Cause {
    readonly by: Extract<typeof Event.Type, { readonly _tag: 'Edited' }>['by'];
    readonly at?: number | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const caretAt = (offset: number): Span => ({ start: offset, end: offset });

const isCaret = ({ start, end }: Span): boolean => start === end;

// --- [EDITS]

const mapOffset =
    ({ start, end, inserted }: ReturnType<TokenText['change']>) =>
    (offset: number): number =>
        offset >= end ? offset + inserted.length - (end - start) : Math.min(offset, start + inserted.length);

const matchTrigger = ({ value, selection }: Draft, { triggers = [] }: Given, dismissed: readonly number[]) => (isCaret(selection) ? Option.filter(TextTrigger.match(value.text, selection.end, triggers), ({ start }) => !dismissed.includes(start)) : Option.none());

const withMatch = (state: Held, match: Held['match'], events: readonly (typeof Event.Type)[] = []) => {
    const closes = Option.isNone(match) && Option.isSome(state.shown);
    return { state: { ...state, match, shown: closes ? Option.none() : state.shown }, emit: [...events, ...(closes ? [Event.Matched({ match: Option.none() })] : [])] };
};

const moveSelection = (state: Held, selection: Span, args: Given) => {
    const { history, dismissed } = state;
    const present = { ...history.present, selection };
    const stays = Equal.equals(selection, history.present.selection);
    const match = Option.filter(matchTrigger(present, args, dismissed), ({ start }) => Option.exists(state.match, (held) => held.start === start));
    return withMatch({ ...state, history: stays ? history : UndoHistory.replace(history, present) }, match, stays ? [] : [Event.Selected({ selection })]);
};

const applyHistory = (state: Held, history: UndoHistory<Draft>, args: Given, by: Cause['by']) => {
    const { value, selection } = history.present;
    const dismissed = Array.match(state.dismissed, {
        onEmpty: () => state.dismissed,
        onNonEmpty: (signs) => {
            const change = state.history.present.value.change(value);
            return signs.filter((sign) => sign < change.start || sign >= change.end).map(mapOffset(change));
        },
    });
    return withMatch({ ...state, history, dismissed, reported: Array.append(state.reported, { value, history }) }, by === 'history' ? Option.none() : matchTrigger(history.present, args, dismissed), [Event.Edited({ value, selection, by })]);
};

const applyEdit = (state: Held, { value: next, selection }: Draft, args: Given, { by, at }: Cause) => {
    const { history, composing = history } = state;
    const { present: from } = composing;
    const typedAt = from.selection.start;
    const value = args.multiline === false && next.text.includes('\n') ? TokenText.make({ text: next.text.replaceAll('\n', ' '), tokens: next.tokens }) : next;
    const present = { value, selection };
    const joins = by !== 'typing' || !/^\s\S/v.test(value.text.slice(Math.max(0, typedAt - 1), typedAt + 1));
    const edited = Equal.equals(value, from.value) ? UndoHistory.replace(composing, present) : UndoHistory.commit(composing, present, { step: at === undefined ? undefined : { kind: by, at }, joins });
    return Equal.equals(value, history.present.value) ? moveSelection(state, selection, args) : applyHistory(state, edited, args, by);
};

const replaceSpan = (state: Held, base: TokenText, span: Span, inserted: TokenText, args: Given, cause: Cause): Reply => {
    const caret = span.start + inserted.length;
    return { ...applyEdit({ ...state, select: [caret, caret] }, { value: base.replace(span, inserted), selection: caretAt(caret) }, args, cause), consume: true };
};

const restoreStep = (state: Held, step: typeof UndoHistory.undo, args: Given) => (): Option.Option<Reply> => {
    const history = step(state.history);
    const { start, end } = history.present.selection;
    const restored = history === state.history ? { state } : applyHistory({ ...state, select: [start, end] }, history, args, 'history');
    return Option.some({ ...restored, consume: true });
};

const rebase = (present: TokenText, { from, to }: Held['pending'][number]): TokenText => {
    const ours = from.change(present);
    const { start, end, inserted } = from.change(to);
    const shift = end <= ours.start ? 0 : present.length - from.length;
    return end <= ours.start || start >= ours.end ? present.replace({ start: start + shift, end: end + shift }, inserted) : to;
};

const applyOwnerChanges = (state: Held, args: Given, since?: UndoHistory<Draft>): Option.Option<Reply> => {
    const { composing, history, pending } = state;
    const { value: owned } = args;
    const { value, selection } = history.present;
    const merged = Array.reduce(pending, value, rebase);
    const shift = value.change(merged);
    const composed = composing?.present.value.change(value);
    const apart = composed !== undefined && (shift.end <= composed.start || shift.start >= composed.start + composed.inserted.length);
    const goes = mapOffset(shift);
    const start = goes(selection.start);
    const end = goes(selection.end);
    const { state: next, emit } = applyEdit({ ...state, pending: [], composing: since, select: [start, end] }, { value: merged, selection: { start, end } }, args, { by: 'owner' });
    const isAnswer = Equal.equals(next.history.present.value, owned);
    const told = isAnswer ? emit.map((event) => (Event.guards.Edited(event) ? Event.Selected({ selection: event.selection }) : event)) : emit;
    const reported = isAnswer ? Array.prepend(state.reported.slice(1), { value: owned, history: next.history }) : next.reported;
    return apart ? Option.none() : Option.some({ state: { ...next, composing: undefined, reported }, emit: told, after: 0 });
};

const reports = (node: HTMLElement, args: Given, changes?: Stream.Stream<Given>): Stream.Stream<() => typeof Event.Type> => {
    const readSelection = (state: Held, now: Given) => {
        const { span, splits, backward } = Editable.selectionOf(node);
        return Option.match(state.focused && state.composing === undefined ? span : Option.none(), {
            onNone: () => ({ state, emit: [] }),
            onSome: (selection) => {
                const { start, end } = selection;
                const covered = backward ? ([end, start] as const) : ([start, end] as const);
                return moveSelection({ ...state, select: splits ? covered : state.select }, selection, now);
            },
        });
    };

    const placeMatch = (state: Held): Option.Option<Reply> =>
        (state.focused ? state.match : Option.none()).pipe(
            Option.map((match) => {
                const { left, top } = node.getBoundingClientRect();
                const box = Editable.boxOf(node, { start: match.start, end: match.start + match.sign.length });
                return Option.some({ ...match, place: { x: box.left - left, y: box.top - top, height: box.height } });
            }),
            Option.filter((shown) => !Equal.equals(shown, state.shown)),
            Option.map((shown) => ({ state: { ...state, shown }, emit: [Event.Matched({ match: shown })] })),
        );

    const settle = (state: Held, now: Given): Reply | undefined =>
        Option.liftPredicate(state, ({ pending }) => pending.length > 0).pipe(
            Option.flatMap((owing) => applyOwnerChanges(owing, now)),
            Option.orElse(() => placeMatch(state)),
            Option.getOrUndefined,
        );

    const applyAnswer = (state: Held, now: Given): Reply | undefined => {
        const { reported, taken } = state;
        const { value } = now;
        const seen = reported.slice(0, taken + 1);
        const last = seen.at(-1) ?? reported[0];
        const kept = seen.findLast((report) => Equal.equals(report.value, value));
        const goes = mapOffset(last.value.change(value));
        const { start, end } = last.history.present.selection;
        const history = kept?.history ?? UndoHistory.commit(last.history, { value, selection: { start: goes(start), end: goes(end) } });
        const known = { ...state, taken: 0, reported: Array.prepend(reported.slice(taken + 1), { value, history }) };
        const owing = { ...known, pending: [...state.pending, { from: last.value, to: value }] };
        return kept === last ? { state: known } : Option.getOrElse(applyOwnerChanges(owing, now, kept?.history), () => ({ state: owing }));
    };

    const readBack = (state: Held, now: Given, cause: Cause) => {
        const value = Editable.read(node);
        const selection = Option.getOrElse(Editable.selectionOf(node).span, () => caretAt(value.length));
        return applyEdit(state, { value, selection }, now, cause);
    };

    // --- [KEYS]

    const stepOverToken = (state: Held, right: boolean, extends_: boolean): Option.Option<Reply> => {
        const { value, selection } = state.history.present;
        const { backward } = Editable.selectionOf(node);
        const forward = right !== node.matches(':dir(rtl)');
        const from = backward ? selection.end : selection.start;
        const to = backward ? selection.start : selection.end;
        const next = forward ? to + 1 : to - 1;
        const beside = value.slice(Math.min(to, next), Math.max(to, next));
        return beside.tokens.length > 0 && (extends_ || isCaret(selection)) ? Option.some({ state: { ...state, select: [extends_ ? from : next, next] }, consume: true }) : Option.none();
    };

    const handleKey = (state: Held, event: KeyboardEvent, now: Given): Option.Option<Reply> => {
        const { history, dismissed, match } = state;
        const { hasSuggestions = false, multiline = true, submitKey } = now;
        const emits = (report: typeof Event.Type) => () => Option.some({ state, emit: [report], consume: true });
        const reopen = () =>
            Option.map(matchTrigger(history.present, now, []), (found) => {
                const opened = { ...state, match: Option.some(found), dismissed: dismissed.filter((sign) => sign !== found.start) };
                return { ...Option.getOrElse(placeMatch(opened), () => ({ state: opened })), consume: true };
            });
        const dismiss = () => Option.map(match, ({ start }) => ({ ...withMatch({ ...state, dismissed: [...dismissed, start] }, Option.none()), consume: true }));
        const choose = emits(Event.Chosen({ keepQuery: false }));
        const choices = [
            ['ArrowUp', emits(Event.Stepped({ by: -1 }))],
            ['ArrowDown', emits(Event.Stepped({ by: 1 }))],
            ['Enter', choose],
            ['Tab', choose],
            ['Shift+Enter', emits(Event.Chosen({ keepQuery: true }))],
            ['Escape', dismiss],
        ] as const;
        const submit = () => Option.some({ state, emit: event.repeat ? [] : [Event.Submitted()], consume: true });
        const sends = multiline ? Array.fromNullishOr(submitKey) : (['Enter', 'Shift+Enter'] as const);
        const acts = [
            ...(hasSuggestions && Option.isSome(match) ? choices : []),
            ...sends.map((chord) => [chord, submit] as const),
            ['Mod+Z', restoreStep(state, UndoHistory.undo, now)],
            ['Mod+Shift+Z', restoreStep(state, UndoHistory.redo, now)],
            ['Mod+Y', restoreStep(state, UndoHistory.redo, now)],
            ['Control+Space', reopen],
            ['ArrowLeft', () => stepOverToken(state, false, false)],
            ['ArrowRight', () => stepOverToken(state, true, false)],
            ['Shift+ArrowLeft', () => stepOverToken(state, false, true)],
            ['Shift+ArrowRight', () => stepOverToken(state, true, true)],
        ] as const;
        const free = !(event.defaultPrevented || isCompositionKey(event, state.composed));
        return Option.flatMap(
            Array.findFirst(free ? acts : [], ([chord]) => matchesKeyboardEvent(event, chord)),
            ([, act]) => act(),
        );
    };

    // --- [INPUT]

    const deleteTarget = (state: Held, target: Span, { inputType, timeStamp }: InputEvent, now: Given): Option.Option<Reply> => {
        const { value, selection } = state.history.present;
        const beside = inputType.includes('Backward') ? { start: Math.max(0, target.start - 1), end: target.start } : { start: target.end, end: Math.min(value.length, target.end + 1) };
        const span = isCaret(target) ? beside : target;
        const erased = value.slice(span.start, span.end);
        const leave = (text: string) => replaceSpan(state, value, span, TokenText.of(text), now, { by: 'deletion', at: timeStamp });
        const policies = { remove: () => leave(''), select: (): Reply => ({ state: { ...state, select: [span.start, span.end] }, consume: true }), revert: ({ source, label }: typeof TokenText.Token.Type) => leave(source ?? label) };
        const alone = erased.length === 1 && isCaret(selection) ? Array.head(erased.tokens) : Option.none();
        const reply = Option.match(alone, { onNone: () => leave(''), onSome: policies[now.tokenDeletion ?? 'remove'] });
        return erased.tokens.length > 0 || isCaret(target) ? Option.some(reply) : Option.none();
    };

    const handleInput = (state: Held, event: InputEvent, now: Given): Option.Option<Reply> => {
        const { inputType, data, dataTransfer, timeStamp } = event;
        const { value, selection } = state.history.present;
        const target = Option.getOrElse(Editable.targetOf(node, event), () => selection);
        const put = (text: string, at?: number) => Option.some(replaceSpan(state, value, target, TokenText.of(text), now, { by: 'typing', at }));
        const breaks = () => (now.multiline === false ? Option.some({ state, emit: [Event.Submitted()], consume: true }) : put('\n'));
        const own: Record.ReadonlyRecord<string, () => Option.Option<Reply>> = { historyUndo: restoreStep(state, UndoHistory.undo, now), historyRedo: restoreStep(state, UndoHistory.redo, now), insertParagraph: breaks, insertLineBreak: breaks };
        const over = () => (value.slice(target.start, target.end).tokens.length > 0 ? put(data ?? dataTransfer?.getData('text/plain') ?? '', timeStamp) : Option.none());
        const act = own[inputType] ?? (inputType.startsWith('delete') ? () => deleteTarget(state, target, event, now) : over);
        return state.composing !== undefined || !event.cancelable ? Option.none() : act();
    };

    // --- [TRANSFER]

    const copySelection = (state: Held, data: DataTransfer | null, reply: Reply): Option.Option<Reply> => {
        const { value, selection } = state.history.present;
        const part = value.slice(selection.start, selection.end);
        return Option.fromNullOr(part.length === 0 ? null : data).pipe(
            Option.map((held) => {
                held.setData('text/plain', part.label);
                held.setData('text/html', Editable.toHtml(part));
                return reply;
            }),
        );
    };

    const insertData = (state: Held, data: DataTransfer, base: TokenText, selection: Span, now: Given): Reply => {
        const { accept = [] } = now;
        const { types } = data;
        const items = ClipboardItems.read(data);
        const files = Array.fromIterable(data.files);
        const pictured = files.length > 0 && accept.includes('Files') && !(types.includes('text/html') && types.includes('text/plain'));
        const written = items.map((item) => Option.match(Editable.fromHtml(item['text/html'] ?? ''), { onNone: () => [item['text/plain'] ?? ''], onSome: ({ parts }) => parts }));
        const inserted = TokenText.of(...Array.intersperse(written, ['\n']).flat());
        const inserts = () => (inserted.length === 0 ? { state, consume: true } : replaceSpan(state, base, selection, inserted, now, { by: 'transfer' }));
        return pictured || items.some((item) => accept.some((type) => type in item)) ? { state, emit: [Event.Received({ items, files, selection })], consume: true } : inserts();
    };

    const dropData = (state: Held, { dataTransfer, clientX, clientY, ctrlKey, altKey }: DragEvent, now: Given): Option.Option<Reply> => {
        const { value } = state.history.present;
        const source = (ctrlKey || altKey ? undefined : state.dragged) ?? caretAt(0);
        const at = Option.getOrElse(Editable.offsetAt(node, clientX, clientY), () => value.length);
        const rest = value.replace(source, TokenText.of());
        const lands = caretAt(mapOffset({ ...source, inserted: TokenText.of() })(at));
        const outside = at <= source.start || at >= source.end;
        return Option.map(Option.fromNullOr(dataTransfer), (data) => (outside ? insertData(state, data, rest, lands, now) : { state, consume: true }));
    };

    const whenEditable =
        <E>(act: (state: Held, event: E, now: Given) => Option.Option<Reply>, reads = false) =>
        (state: Held, event: E, now: Given): Reply | undefined => {
            const seen = readSelection(state, now);
            return Option.match(now.readOnly === true && !reads ? Option.none() : act(seen.state, event, now), { onNone: () => (seen.emit.length === 0 && seen.state.select === state.select ? undefined : seen), onSome: (reply) => ({ ...reply, emit: [...seen.emit, ...(reply.emit ?? [])] }) });
        };

    const initial = UndoHistory.start({ value: args.value, selection: caretAt(args.value.length) });

    return track.reports<Given, Held, typeof Event.Type>(
        {
            initial: { history: initial, reported: [{ value: args.value, history: initial }], taken: 0, pending: [], focused: node.matches(':focus'), match: Option.none(), shown: Option.none(), dismissed: [], composed: -Infinity },
            listeners: [
                [
                    node,
                    {
                        keydown: whenEditable(handleKey),
                        beforeinput: whenEditable(handleInput),
                        input: (state, event, now) => (event instanceof InputEvent ? readBack(state, now, { by: event.inputType.startsWith('delete') ? 'deletion' : 'typing', at: event.timeStamp }) : undefined),
                        compositionstart: (state) => ({ state: { ...state, composing: state.history } }),
                        compositionend: (state, { timeStamp }, now) => {
                            const { state: read, emit } = readBack(state, now, { by: 'typing', at: timeStamp });
                            return { state: { ...read, composing: undefined, composed: timeStamp }, emit, after: 0 };
                        },
                        copy: whenEditable((state, { clipboardData }) => copySelection(state, clipboardData, { state, consume: true }), true),
                        cut: whenEditable((state, { clipboardData }, now) => copySelection(state, clipboardData, replaceSpan(state, state.history.present.value, state.history.present.selection, TokenText.of(), now, { by: 'transfer' }))),
                        paste: whenEditable((state, { clipboardData }, now) => Option.map(Option.fromNullOr(clipboardData), (data) => insertData(state, data, state.history.present.value, state.history.present.selection, now))),
                        dragstart: whenEditable((state, { dataTransfer }) => copySelection(state, dataTransfer, { state: { ...state, dragged: state.history.present.selection } }), true),
                        dragend: (state) => ({ state: { ...state, dragged: undefined } }),
                        drop: whenEditable(dropData),
                        focus: (state) => {
                            const { value, selection } = state.history.present;
                            const pressed = node.matches(':active') && value.length > 0;
                            return { state: { ...state, focused: true, select: pressed ? state.select : [selection.start, selection.end] }, after: 0 };
                        },
                        blur: (state) => withMatch({ ...state, focused: false, dismissed: [], history: UndoHistory.replace(state.history, state.history.present) }, Option.none()),
                    },
                    { capture: true },
                ],
                [node.ownerDocument, { selectionchange: (state, _, now) => readSelection(state, now) }],
            ],
            onElapsed: settle,
            onFlush: settle,
            onTaken: (state, event) => {
                const { reported, taken } = state;
                const accepted = () => ({ ...state, taken: 0, reported: Array.prepend(reported.slice(taken + 1), reported[taken] ?? reported[0]) });
                return Event.matchOrElse(event, { Edited: () => ({ ...state, taken: taken + 1 }), Submitted: accepted, Chosen: accepted, Received: accepted }, () => state);
            },
            onAnswer: applyAnswer,
            draw: ({ history: { present }, composing, focused, select }, before, { readOnly = false, multiline = true }) => {
                const { value, selection } = present;
                const redrawn = composing === undefined && Editable.render(node, value) ? [[selection.start, selection.end] as const] : [];
                const targets = select === before.select ? redrawn : Array.fromNullishOr(select);
                const left = before.focused && !focused && !multiline ? [0] : [];
                node.setAttribute('contenteditable', readOnly ? 'false' : 'plaintext-only');
                node.toggleAttribute('data-empty', value.length === 0);
                Editable.mark(node, selection);
                left.forEach((start) => {
                    node.scrollTo({ left: start });
                });
                (node.matches(':focus') ? targets : []).forEach((points) => {
                    Editable.select(node, points);
                });
            },
        },
        args,
        changes,
    );
};

const mount = Mount.makeStream('TextEditor', { args: Args }, reports);

const TextEditor = Object.assign((args: Given) => Mount.map(mount(args), (report) => report()), { Args, Event });

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextEditor };
