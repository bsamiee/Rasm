import { Array, Data, type Effect, Formatter, Function, Inspectable, Option, Redactable, Redacted } from 'effect';
import type { CommandLine } from 'effect/process';
import type { CallExpr, DblQuoted, Node, ShPrinterOptions, Stmt, Word, WordPart } from 'sh-syntax';
import type { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import type { Scope } from '#/evaluation/scope';
import type { Editor } from '#/syntax/editor';
import { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Reading = Partial<Pick<Parameters<typeof Expansion.of>[1], 'scope' | 'programs'>>;

class Script extends Data.Class<{
    readonly source: string;
    readonly redacted: readonly { readonly start: number; readonly end: number; readonly secret: Redacted.Redacted<unknown> }[];
    readonly scope: Scope;
    readonly tree: Tree;
    readonly split: (node: Word | DblQuoted) => Option.Option<Word>;
    readonly invocations: Effect.Effect<readonly Invocation[], ShellError>;
    readonly after: Effect.Effect<Option.Option<Scope>, ShellError>;
    readonly edit: (edits: Parameters<Editor['apply']>[0]) => Effect.Effect<Script, ShellError>;
    readonly format: (options?: ShPrinterOptions) => Effect.Effect<Script, ShellError>;
}> {
    // --- [COMMAND]

    get dialect(): Scope['dialect'] {
        return this.scope.dialect;
    }

    get isRedacted(): boolean {
        return Array.isReadonlyArrayNonEmpty(this.redacted);
    }

    get simpleCommand() {
        const { stmts } = this.tree.syntax;
        return Option.filter(
            Array.head(stmts),
            (stmt): stmt is Stmt & { readonly cmd: CallExpr & { readonly args: Array.NonEmptyArray<Word> } } => stmts.length === 1 && !stmt.negated && !stmt.coprocess && !Tree.isAsynchronous(stmt) && stmt.cmd?.type === 'CallExpr' && stmt.cmd.assigns.length === 0 && Array.isArrayNonEmpty(stmt.cmd.args),
        );
    }

    argv<const Operands extends readonly CommandLine.Word[]>(...operands: Operands) {
        const { binary } = this.dialect;
        return [binary, '-c', this.isRedacted ? Redacted.make(this.source) : this.source, binary, ...operands] as const;
    }

    // --- [EXPANSION]

    expand(word: Word, reading: Reading = {}): Expansion {
        return Expansion.of(word, { ...this.#read(reading), role: this.tree.role(word) });
    }

    calculate(node: Parameters<typeof Expansion.calculate>[0], reading: Reading = {}): Expansion {
        return Expansion.calculate(node, this.#read(reading));
    }

    readonly texts = Function.memoize((node: Node): readonly string[] => this.tree.reach(node).flatMap((link) => (link.node.type === 'Word' ? Option.toArray(this.expand(link.node).text) : [])));

    #read({ scope = this.scope, programs = new Map<Node, readonly string[]>() }: Reading) {
        const { redacted, split, tree } = this;
        const secret = this.isRedacted ? (part: WordPart) => redacted.some(({ start, end }) => tree.start(part) < end && tree.end(part) > start) : Function.constFalse;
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
