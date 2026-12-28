import { Array, Data, type Effect, Formatter, Function, Inspectable, Iterable, Option, Predicate, Redactable, Redacted } from 'effect';
import type { CommandLine } from 'effect/process';
import { BinCmdOperator, type CallExpr, type Node, type ShPrinterOptions, type Stmt, type Word, type WordPart } from 'sh-syntax';
import type { Processor } from 'sh-syntax/sync';
import type { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import { Parameter } from '#/evaluation/parameter';
import { Scope } from '#/evaluation/scope';
import type { Editor } from '#/syntax/editor';
import { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Reading = Partial<Pick<Parameters<typeof Expansion.of>[1], 'scope' | 'programs'>>;

abstract class Script extends Data.Class<{ readonly source: string; readonly redacted: readonly { readonly start: number; readonly end: number; readonly secret: Redacted.Redacted<unknown> }[]; readonly scope: Scope; readonly tree: Tree }> {
    abstract readonly invocations: Effect.Effect<readonly Invocation[], ShellError>;
    abstract readonly after: Effect.Effect<Option.Option<Scope>, ShellError>;
    abstract readonly edit: (edits: Parameters<typeof Editor.apply>[1]) => Effect.Effect<Script, ShellError>;
    abstract readonly format: (options?: ShPrinterOptions) => Effect.Effect<Script, ShellError>;
    readonly #reading;

    protected constructor({ source, redacted }: Pick<Script, 'source' | 'redacted'>, tree: Tree, scope: Scope, split: Parameters<typeof Expansion.of>[1]['split']) {
        super({ source, redacted, tree, scope });
        this.#reading = { scope, split: Function.memoize(split), secret: this.isRedacted ? (part: WordPart) => redacted.some(({ start, end }) => tree.start(part) < end && tree.end(part) > start) : Function.constFalse };
    }

    // --- [COMMAND]

    get dialect(): Scope['dialect'] {
        return this.scope.dialect;
    }

    get isRedacted(): boolean {
        return Array.isReadonlyArrayNonEmpty(this.redacted);
    }

    static parseCommand(processor: Processor, dialect: Scope['dialect']) {
        const parse = Option.liftThrowable((source: string) => processor(source, { variant: dialect.variant }));
        const reading = { role: 'Argument', split: Option.none, secret: Function.constFalse, scope: Scope.start({ dialect, processor }).clear(Parameter.unknown()) } as const;
        const unbraced = Option.liftThrowable((word: Word) => !processor.splitBraces(word).changed);
        const expand = (word: Word) => {
            const { exact, errors, text } = Expansion.of(word, reading);
            return exact && errors.length === 0 ? text : Option.none();
        };
        const read = (word: Word, index: number) => {
            const literal = word.parts.every((part) => part.type === 'Lit' || (part.type === 'SglQuoted' && !part.dollar) || (part.type === 'DblQuoted' && !part.dollar && part.parts.every(({ type }) => type === 'Lit')));
            const alias = Option.exists(Tree.literal(word), (name) => !name.includes('\\') && Option.isSome(dialect.expandAlias(name, index === 0)));
            const braces = dialect.options.braceexpand && word.parts.some((part) => part.type === 'Lit' && part.value.includes('{'));
            return literal && !alias && (!braces || Option.contains(unbraced(word), true)) ? expand(word) : Option.none();
        };
        const stages = (stmt: Stmt | null): Iterable<Option.Option<Array.NonEmptyReadonlyArray<string>>> => {
            const plain = stmt?.redirs.length === 0 && stmt.comments.length === 0 && stmt.semicolon.line === 0 ? stmt : undefined;
            const call = () => (plain !== undefined && isSimple(plain) ? Option.filter(Option.all(plain.cmd.args.values().map(read)), Array.isArrayNonEmpty) : Option.none());
            return plain?.cmd?.type === 'BinaryCmd' && plain.cmd.op === BinCmdOperator.AndStmt && isForeground(plain) ? Iterable.flatMap([plain.cmd.x, plain.cmd.y], stages) : [call()];
        };
        return (source: string, matches: Predicate.Predicate<Array.NonEmptyReadonlyArray<string>> = Function.constTrue) =>
            (source.isWellFormed() && !source.includes('\0') ? parse(source) : Option.none()).pipe(
                Option.flatMap(({ stmts, lastComments }) => (lastComments.length === 0 && Predicate.isTupleOf(stmts, 1) ? Option.all(stages(stmts[0])) : Option.none())),
                Option.map(Array.filter(matches)),
                Option.filter(Predicate.isTupleOf(1)),
                Option.map(Array.headNonEmpty),
            );
    }

    get simpleCommand() {
        const { stmts } = this.tree.syntax;
        return stmts.length === 1 ? Option.filter(Array.head(stmts), isSimple) : Option.none();
    }

    argv<const Operands extends readonly CommandLine.Word[]>(...operands: Operands) {
        const { binary } = this.dialect;
        return [binary, '-c', this.isRedacted ? Redacted.make(this.source) : this.source, binary, ...operands] as const;
    }

    // --- [EXPANSION]

    expand(word: Word, reading: Reading = {}): Expansion {
        return Expansion.of(word, { ...this.#reading, ...reading, role: this.tree.role(word) });
    }

    calculate(node: Parameters<typeof Expansion.calculate>[0], reading: Reading = {}): Expansion {
        return Expansion.calculate(node, { ...this.#reading, ...reading });
    }

    readonly texts = Function.memoize((node: Node) => Object.freeze(this.tree.reach(node).flatMap((link) => (link.node.type === 'Word' ? Option.toArray(this.expand(link.node).text) : []))));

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const isForeground = (stmt: Stmt) => !stmt.negated && !stmt.coprocess && !Tree.isAsynchronous(stmt);
const isSimple = (stmt: Stmt): stmt is Stmt & { readonly cmd: CallExpr & { readonly args: Array.NonEmptyArray<Word> } } => isForeground(stmt) && stmt.cmd?.type === 'CallExpr' && stmt.cmd.assigns.length === 0 && Array.isArrayNonEmpty(stmt.cmd.args);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Script };
