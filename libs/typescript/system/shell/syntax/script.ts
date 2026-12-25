import { Array, Data, type Effect, Formatter, Function, Inspectable, type Option, Redactable, Redacted } from 'effect';
import type { CommandLine } from 'effect/process';
import type { ArithmExpr, DblQuoted, Node, Word } from 'sh-syntax';
import type { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/errors';
import { Expansion } from '#/evaluation/expansion';
import type { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';
import type { Tree } from '#/syntax/tree';

// --- [TYPES] ---------------------------------------------------------------------------

type Reading = { readonly scope?: Scope; readonly programs?: ReadonlyMap<Node, readonly string[]> };

class Script extends Data.Class<{
    readonly source: string;
    readonly redacted: readonly { readonly start: number; readonly end: number; readonly shown: Redacted.Redacted<unknown> }[];
    readonly scope: Scope;
    readonly tree: Tree;
    readonly split: (node: Word | DblQuoted) => Option.Option<Word>;
    readonly invocations: Effect.Effect<readonly Invocation[], ShellError>;
}> {
    // --- [SOURCE]

    get dialect(): Dialect {
        return this.scope.dialect;
    }

    get isRedacted(): boolean {
        return Array.isReadonlyArrayNonEmpty(this.redacted);
    }

    argv(...operands: readonly CommandLine.Word[]): Array.NonEmptyReadonlyArray<CommandLine.Word> {
        return Array.make(this.dialect.binary, '-c', this.isRedacted ? Redacted.make(this.source) : this.source, this.dialect.binary, ...operands);
    }

    // --- [EXPANSION]

    expand(word: Word, at: Reading = {}): Expansion {
        return Expansion.of(word, { ...this.#read(at), role: this.tree.role(word) });
    }

    calculate(expression: ArithmExpr | null, at: Reading = {}): ReturnType<typeof Expansion.calculate> {
        return Expansion.calculate(expression, this.#read(at));
    }

    #read({ scope = this.scope, programs = new Map() }: Reading) {
        const { redacted, split, tree } = this;
        const secret = this.isRedacted ? (part: Node) => redacted.some(({ start, end }) => tree.sourceIndex(part.start) < end && tree.sourceIndex(part.end) > start) : Function.constFalse;
        return { scope, programs, split, secret };
    }

    // --- [DISPLAY]

    override toString() {
        const [rest, spans] = Array.mapAccum(this.redacted, 0, (at, { start, end, shown }) => [end, `${this.source.slice(at, start)}${Formatter.format(shown)}`]);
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
