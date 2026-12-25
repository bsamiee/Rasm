import { Data } from 'effect';
import type { AtRule, Declaration, Rule } from 'postcss';
import type { FixObject } from 'stylelint';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly start: number; readonly end: number };
type Edit = Span & { readonly text: string };

abstract class NodeText<N extends AtRule | Declaration | Rule> extends Data.Class<{ readonly node: N; readonly text: string }> {
    #applied: readonly Edit[] = [];

    static cached<N extends AtRule | Declaration | Rule, T extends NodeText<N>>(read: (node: N) => string, make: (fields: { readonly node: N; readonly text: string }) => T): (node: N) => T {
        const parsed = new WeakMap<N, T>();
        return (node) => {
            const text = read(node);
            const prior = parsed.get(node);
            const current = prior?.text === text ? prior : make({ node, text });
            parsed.set(node, current);
            return current;
        };
    }

    static verbatim(text: string, raw: { readonly raw: string; readonly value: string } | undefined): string {
        return raw?.value === text ? raw.raw : text;
    }

    // --- [POSITIONS]

    abstract get offset(): number;

    at(span?: Span, edits: readonly Edit[] = []): { readonly node: N; readonly index: number; readonly endIndex: number; readonly fix: FixObject | undefined } {
        const { node, offset, text } = this;
        const { start, end } = span ?? { start: 0, end: text.length };
        const fix = {
            node,
            apply: () => {
                this.edit(edits);
            },
        };
        return { node, index: offset + start, endIndex: offset + end, fix: edits.length > 0 ? fix : undefined };
    }

    // --- [FIXES]

    protected abstract write(text: string): void;

    edit(edits: readonly Edit[]): void {
        const isBlocked = this.#applied.some((applied) => edits.some(({ start, end }) => start < applied.end && applied.start < end));
        this.#applied = [...this.#applied, ...(isBlocked ? [] : edits)].toSorted((left, right) => left.start - right.start);
        this.write(this.#applied.reduceRight((text, { start, end, text: insert }) => `${text.slice(0, start)}${insert}${text.slice(end)}`, this.text));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { NodeText };
