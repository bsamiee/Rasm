import { history, invertedEffects, isolateHistory, redo, undo } from '@codemirror/commands';
import { foldedRanges, foldEffect } from '@codemirror/language';
import { Annotation, type ChangeSpec, EditorSelection, EditorState, type Extension, type RangeSet, type RangeValue, StateEffect, type Text, Transaction } from '@codemirror/state';
import { type Command, EditorView, keymap } from '@codemirror/view';
import { Array, Effect, Hash, Iterable, Option, type Scope, TextDiff } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly from: number; readonly to: number };

type Pane = { readonly view: EditorView; readonly onChange: (value: string) => unknown };

const isForwarded = Annotation.define<true>();

const editingPane = StateEffect.define<string>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const reverse = (text: string): string => text.split('').toReversed().join('');

const countMatches = (one: string, other: string): number => {
    const length = Math.min(one.length, other.length);
    const index = one
        .slice(0, length)
        .split('')
        .findIndex((unit, position) => unit !== other[position]);
    return index === -1 ? length : index;
};

const diffChanges = (before: string, after: string): readonly ChangeSpec[] => {
    const runs = Iterable.groupWith(TextDiff.lines(before, after), (one, other) => (one._tag === 'Equal') === (other._tag === 'Equal'));
    return Array.mapAccum(runs, 0, (from, run): readonly [number, ChangeSpec] => {
        const joinWithout = (omittedTag: TextDiff.Edit<string>['_tag']) => run.flatMap(({ _tag, items }) => (_tag === omittedTag ? [] : items)).join('');
        const deletedText = joinWithout('Insert');
        const insertedText = joinWithout('Delete');
        const start = countMatches(deletedText, insertedText);
        const end = countMatches(reverse(deletedText.slice(start)), reverse(insertedText.slice(start)));
        return [from + deletedText.length, deletedText === insertedText ? [] : { from: from + start, to: from + deletedText.length - end, insert: insertedText.slice(start, insertedText.length - end) }];
    })[1];
};

const fingerprint = (text: string): string => `${text.length} ${Hash.string(text)}`;

class CodeDocument {
    readonly #panes = new Map<string, Pane>();
    readonly #closedPanes = new Map<string, { readonly selection: EditorSelection; readonly folds: readonly Span[]; readonly scroll: StateEffect<unknown> }>();
    readonly #lineBreak: string;
    #state: EditorState;
    #lastEditingPane = '';
    #reportedFingerprints: readonly string[] = [];

    constructor(value: string, config: Parameters<typeof history>[0]) {
        this.#lineBreak = value.includes('\r\n') ? '\r\n' : '\n';
        this.#state = EditorState.create({ doc: value, extensions: [EditorState.allowMultipleSelections.of(true), history(config), invertedEffects.of(({ effects }) => effects.filter((effect) => effect.is(editingPane)))] });
    }

    static toRanges<T extends RangeValue>(set: RangeSet<T>, from = 0, to: number = Number.POSITIVE_INFINITY): readonly (Span & { readonly value: T })[] {
        return Array.unfold(set.iter(from), (cursor) => {
            const { value } = cursor;
            const range = value === null || cursor.from > to ? Option.none() : Option.some({ from: cursor.from, to: cursor.to, value });
            cursor.next();
            return Option.map(range, (entry) => [entry, cursor]);
        });
    }

    get text(): string {
        return this.#state.doc.sliceString(0, undefined, this.#lineBreak);
    }

    offset(doc: Text, position: number): number {
        return position + (this.#lineBreak.length - 1) * (doc.lineAt(position).number - 1);
    }

    attach(pane: string, parent: HTMLElement, onChange: Pane['onChange'], extensions: Extension): Effect.Effect<EditorView, never, Scope.Scope> {
        const step = (command: typeof undo) => () => this.#step(command, pane);
        const steps = [
            EditorView.domEventHandlers({ beforeinput: ({ inputType }) => (inputType === 'historyUndo' && this.#step(undo, pane)) || (inputType === 'historyRedo' && this.#step(redo, pane)) }),
            keymap.of([
                { key: 'Mod-z', run: step(undo), preventDefault: true },
                { key: 'Mod-y', mac: 'Mod-Shift-z', run: step(redo), preventDefault: true },
                { linux: 'Ctrl-Shift-z', run: step(redo), preventDefault: true },
            ]),
        ];
        const open = () => {
            const closedState = this.#closedPanes.get(pane);
            const view = new EditorView({
                parent,
                state: EditorState.create({ doc: this.#state.doc, selection: closedState?.selection ?? EditorSelection.single(0), extensions: [EditorState.allowMultipleSelections.of(true), steps, extensions] }),
                ...(closedState !== undefined && { scrollTo: closedState.scroll }),
                dispatchTransactions: (transactions, target) => {
                    target.update(transactions);
                    transactions.filter((transaction) => transaction.docChanged && transaction.annotation(isForwarded) !== true).forEach((transaction) => this.#record(pane, transaction));
                },
            });
            view.dispatch({ effects: (closedState?.folds ?? []).map((fold) => foldEffect.of(fold)) });
            this.#panes.set(pane, { view, onChange });
            return view;
        };
        return Effect.acquireRelease(Effect.sync(open), (view) =>
            Effect.sync(() => {
                this.#panes.delete(pane);
                this.#closedPanes.set(pane, { selection: view.state.selection, folds: CodeDocument.toRanges(foldedRanges(view.state)), scroll: view.scrollSnapshot() });
                view.destroy();
            }),
        );
    }

    write(value: string): void {
        const { text } = this;
        const reportedIndex = this.#reportedFingerprints.lastIndexOf(fingerprint(value));
        this.#reportedFingerprints = value === text ? [] : this.#reportedFingerprints.slice(reportedIndex + 1);
        if (value !== text && reportedIndex === -1) {
            const transaction = this.#state.update({ changes: diffChanges(this.#state.doc.toString(), value.replaceAll('\r\n', '\n')), annotations: isolateHistory.of('full') });
            this.#forward(transaction, {});
            this.#state = transaction.state;
        }
    }

    run(command: Command, pane?: string): boolean {
        const panes = [...this.#panes.values()];
        const { view } = (pane === undefined ? (panes.find((candidate) => candidate.view.hasFocus) ?? panes[0]) : this.#panes.get(pane)) ?? {};
        return view !== undefined && command(view);
    }

    #step(command: typeof undo, pane: string): boolean {
        return command({
            state: this.#state,
            dispatch: (transaction) => {
                const editor = Array.findFirst(transaction.effects, (effect) => (effect.is(editingPane) && this.#panes.has(effect.value) ? Option.some(effect.value) : Option.none()));
                this.#forward(transaction, { selectionPane: Option.getOrElse(editor, () => pane) });
                this.#commit(transaction, pane);
            },
        });
    }

    #record(pane: string, transaction: Transaction): void {
        const withSelection = this.#state.update({ selection: transaction.startState.selection }).state;
        const annotations = [Array.fromNullishOr(transaction.annotation(Transaction.time)).map((time) => Transaction.time.of(time)), Array.fromNullishOr(transaction.annotation(Transaction.userEvent)).map((event) => Transaction.userEvent.of(event)), this.#lastEditingPane === pane ? [] : [isolateHistory.of('before')]];
        const next = withSelection.update({ changes: transaction.changes, selection: transaction.newSelection, effects: editingPane.of(pane), annotations: annotations.flat() });
        this.#lastEditingPane = pane;
        this.#forward(next, { excludedPane: pane });
        this.#commit(next, pane);
    }

    #commit(transaction: Transaction, pane: string): void {
        this.#state = transaction.state;
        const { text } = this;
        this.#reportedFingerprints = [...this.#reportedFingerprints, fingerprint(text)];
        this.#panes.get(pane)?.onChange(text);
    }

    #forward({ changes, newSelection }: Transaction, { selectionPane, excludedPane }: { readonly selectionPane?: string; readonly excludedPane?: string }): void {
        [...this.#panes].filter(([pane]) => pane !== excludedPane).forEach(([pane, { view }]) => view.dispatch({ changes, annotations: isForwarded.of(true), ...(pane === selectionPane && { selection: newSelection, scrollIntoView: true }) }));
        this.#closedPanes.forEach(({ selection, folds, scroll }, pane) => {
            const mappedFolds = folds.map(({ from, to }) => ({ from: changes.mapPos(from, 1), to: changes.mapPos(to, -1) }));
            this.#closedPanes.set(pane, { selection: selection.map(changes), folds: mappedFolds.filter(({ from, to }) => from < to), scroll: scroll.map(changes) ?? scroll });
        });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { CodeDocument };
