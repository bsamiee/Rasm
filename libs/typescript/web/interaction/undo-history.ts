import { Array, Duration, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Step = Schema.Struct({ kind: Schema.String, at: Schema.Finite });

interface UndoHistory<A> {
    readonly past: readonly A[];
    readonly present: A;
    readonly future: readonly A[];
    readonly step: Option.Option<typeof Step.Type>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const keep = <A>(held: A): A => held;

const UndoHistory = {
    of: <Value extends Schema.Top>(value: Value) => Schema.Struct({ past: Schema.Array(value), present: value, future: Schema.Array(value), step: Schema.Option(Step) }),
    start: <A>(present: A): UndoHistory<A> => ({ past: [], present, future: [], step: Option.none() }),
    commit: <A>(history: UndoHistory<A>, present: A, { step, joins = true, pause = '500 millis', depth = 100 }: { readonly step?: typeof Step.Type | undefined; readonly joins?: boolean; readonly pause?: Duration.Input; readonly depth?: number } = {}): UndoHistory<A> => {
        const joined = joins && Option.exists(history.step, ({ kind, at }) => kind === step?.kind && step.at - at < Duration.toMillis(pause));
        return { past: joined ? history.past : Array.takeRight(Array.append(history.past, history.present), depth), present, future: [], step: Option.fromUndefinedOr(step) };
    },
    replace: <A>(history: UndoHistory<A>, present: A): UndoHistory<A> => ({ ...history, present, step: Option.none() }),
    undo: <A>(history: UndoHistory<A>, restore: (held: A, present: A) => A = keep): UndoHistory<A> => Array.matchRight(history.past, { onEmpty: () => history, onNonEmpty: (past, last) => ({ past, present: restore(last, history.present), future: [history.present, ...history.future], step: Option.none() }) }),
    redo: <A>(history: UndoHistory<A>, restore: (held: A, present: A) => A = keep): UndoHistory<A> => Array.matchLeft(history.future, { onEmpty: () => history, onNonEmpty: (next, future) => ({ past: [...history.past, history.present], present: restore(next, history.present), future, step: Option.none() }) }),
    map: <A, B>(history: UndoHistory<A>, change: (held: A) => B): UndoHistory<B> => ({ ...history, past: history.past.map(change), present: change(history.present), future: history.future.map(change) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UndoHistory };
