import { Array, Duration, Option, Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Step = Schema.Struct({ kind: Schema.String, time: Schema.Finite });

interface UndoHistory<A> {
    readonly past: readonly A[];
    readonly present: A;
    readonly future: readonly A[];
    readonly step: Option.Option<typeof Step.Type>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const keepRestored = <A>(restored: A): A => restored;

const UndoHistory = {
    of: <Value extends Schema.Top>(value: Value) => Schema.Struct({ past: Schema.Array(value), present: value, future: Schema.Array(value), step: Schema.Option(Step) }),
    start: <A>(present: A): UndoHistory<A> => ({ past: [], present, future: [], step: Option.none() }),
    commit: <A>(history: UndoHistory<A>, present: A, { step, canJoin = true, pause = '500 millis', depth = 100 }: { readonly step?: typeof Step.Type | undefined; readonly canJoin?: boolean; readonly pause?: Duration.Input; readonly depth?: number } = {}): UndoHistory<A> => {
        const isJoined = canJoin && Option.exists(history.step, ({ kind, time }) => kind === step?.kind && step.time - time < Duration.toMillis(pause));
        return { past: isJoined ? history.past : Array.takeRight(Array.append(history.past, history.present), depth), present, future: [], step: Option.fromUndefinedOr(step) };
    },
    replace: <A>(history: UndoHistory<A>, present: A): UndoHistory<A> => ({ ...history, present, step: Option.none() }),
    undo: <A>(history: UndoHistory<A>, restore: (restored: A, present: A) => A = keepRestored): UndoHistory<A> =>
        Array.matchRight(history.past, { onEmpty: () => history, onNonEmpty: (past, last) => ({ past, present: restore(last, history.present), future: [history.present, ...history.future], step: Option.none() }) }),
    redo: <A>(history: UndoHistory<A>, restore: (restored: A, present: A) => A = keepRestored): UndoHistory<A> =>
        Array.matchLeft(history.future, { onEmpty: () => history, onNonEmpty: (next, future) => ({ past: [...history.past, history.present], present: restore(next, history.present), future, step: Option.none() }) }),
    map: <A, B>(history: UndoHistory<A>, change: (value: A) => B): UndoHistory<B> => ({ ...history, past: history.past.map(change), present: change(history.present), future: history.future.map(change) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { UndoHistory };
