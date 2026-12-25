import { Array, Data, type Effect, Formatter, Function, Inspectable, Option, Redactable, Redacted } from 'effect';
import type { CommandLine } from 'effect/process';
import type { DblQuoted, Node, ShPrinterOptions, Stmt, Word } from 'sh-syntax';
import type { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import type { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';
import type { Editor } from '#/syntax/editor';
import { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Reading = { readonly scope?: Scope; readonly programs?: ReadonlyMap<Node, readonly string[]> };

class Script extends Data.Class<{
    readonly source: string;
    readonly redacted: readonly { readonly start: number; readonly end: number; readonly secret: Redacted.Redacted<unknown> }[];
    readonly scope: Scope;
    readonly tree: Tree;
    readonly split: (node: Word | DblQuoted) => Option.Option<Word>;
    readonly invocations: Effect.Effect<readonly Invocation[], ShellError>;
    readonly after: Effect.Effect<Option.Option<Scope>, ShellError>;
    readonly edit: (edits: (editor: Editor) => readonly ReturnType<Editor['replace']>[]) => Effect.Effect<Script, ShellError>;
    readonly format: (options?: ShPrinterOptions) => Effect.Effect<Script, ShellError>;
}> {
    // --- [SOURCE]

    get dialect(): Dialect {
        return this.scope.dialect;
    }

    get isRedacted(): boolean {
        return Array.isReadonlyArrayNonEmpty(this.redacted);
    }

    get simpleCommand(): Option.Option<Stmt> {
        const [stmt, ...others] = this.tree.syntax.stmts;
        return stmt?.cmd?.type === 'CallExpr' && others.length === 0 && !stmt.negated && !Tree.isAsynchronous(stmt) && stmt.cmd.assigns.length === 0 && stmt.cmd.args.length > 0 ? Option.some(stmt) : Option.none();
    }

    argv(...operands: readonly CommandLine.Word[]): Array.NonEmptyReadonlyArray<CommandLine.Word> {
        return Array.make(this.dialect.binary, '-c', this.isRedacted ? Redacted.make(this.source) : this.source, this.dialect.binary, ...operands);
    }

    // --- [EXPANSION]

    expand(word: Word, reading: Reading = {}): Expansion {
        return Expansion.of(word, { ...this.#read(reading), role: this.tree.role(word) });
    }

    calculate(node: Parameters<typeof Expansion.calculate>[0], reading: Reading = {}): Expansion {
        return Expansion.calculate(node, this.#read(reading));
    }

    readonly texts = Function.memoize((node: Node): readonly string[] => this.tree.reach(node).flatMap((link) => (link.node.type === 'Word' ? Option.toArray(this.expand(link.node).text) : [])));

    #read({ scope = this.scope, programs = new Map() }: Reading) {
        const { redacted, split, tree } = this;
        const secret = this.isRedacted ? (part: Node) => redacted.some(({ start, end }) => tree.sourceIndex(part.start) < end && tree.sourceIndex(part.end) > start) : Function.constFalse;
        return { scope, programs, split, secret };
    }

    // --- [DISPLAY]

    override toString() {
        const [rest, spans] = Array.mapAccum(this.redacted, 0, (offset, { start, end, secret }) => [end, `${this.source.slice(offset, start)}${Formatter.format(secret)}`]);
        return `${spans.join('')}${this.source.slice(rest)}`;
    }

    toJSON() {
        return this.toString();
    }

    [Inspectable.NodeInspectSymbol]() {
        return this.toString();
    }

    [Redactable.symbolRedactable]() {
        return this.toString();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Script };
