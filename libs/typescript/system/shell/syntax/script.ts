import { Array, Boolean, Data, type Effect, Formatter, Inspectable, Option, Redactable, Redacted } from 'effect';
import type { CommandLine } from 'effect/process';
import type { DblQuoted, Word } from 'sh-syntax';
import type { Invocation } from '#/analysis/invocation';
import type { ShellError } from '#/error';
import { Expansion } from '#/evaluation/expansion';
import type { Scope } from '#/evaluation/scope';
import type { Dialect } from '#/syntax/dialect';
import type { Tree } from '#/syntax/tree';

// --- [MODELS] --------------------------------------------------------------------------

class Script extends Data.Class<{
    readonly source: string;
    readonly redacted: readonly { readonly start: number; readonly end: number; readonly shown: Redacted.Redacted<unknown> }[];
    readonly dialect: Dialect;
    readonly scope: Scope;
    readonly tree: Tree;
    readonly braces: ReadonlyMap<Word | DblQuoted, Word>;
    readonly invocations: Effect.Effect<readonly Invocation[], ShellError>;
}> {
    // --- [SOURCE]

    get isRedacted(): boolean {
        return Array.isReadonlyArrayNonEmpty(this.redacted);
    }

    argv(...operands: readonly CommandLine.Word[]): Array.NonEmptyReadonlyArray<CommandLine.Word> {
        return Array.make(this.dialect.binary, '-c', this.isRedacted ? Redacted.make(this.source) : this.source, this.dialect.binary, ...operands);
    }

    // --- [EXPANSION]

    expand(word: Word, scope: Scope = this.scope): { readonly expansion: Expansion; readonly scope: Scope } {
        return Expansion.expand(word, this.dialect, {
            scope,
            braces: (node) => Option.fromUndefinedOr(this.braces.get(node)),
            role: this.tree.role(word),
            secret: (part) => this.redacted.some(({ start, end }) => this.tree.located(part.start) < end && this.tree.located(part.end) > start),
        });
    }

    text(word: Word): Option.Option<string> {
        return Expansion.text(this.expand(word).expansion);
    }

    // --- [DISPLAY]

    override toString() {
        return Boolean.match(this.isRedacted, {
            onFalse: () => this.source,
            onTrue: () => {
                const [rest, shown] = Array.mapAccum(this.redacted, 0, (at, { start, end, shown: hidden }) => [end, `${this.source.slice(at, start)}${Formatter.format(hidden)}`]);
                return `${shown.join('')}${this.source.slice(rest)}`;
            },
        });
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
