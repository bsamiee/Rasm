import { Data, pipe } from 'effect';
import type { AtRule, Declaration, Rule } from 'postcss';
import type { FixObject } from 'stylelint';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly start: number; readonly end: number };
type Edit = Span & { readonly text: string };

// --- [MODELS] --------------------------------------------------------------------------

abstract class Source<N extends AtRule | Declaration | Rule> extends Data.Class<{ readonly node: N; readonly source: string }> {
    // --- [PARSING]

    static cached<N extends AtRule | Declaration | Rule, S extends Source<N>>(read: (node: N) => string, make: (fields: { readonly node: N; readonly source: string }) => S): (node: N) => S {
        const held = new WeakMap<N, S>();
        return (node) => {
            const source = read(node);
            const prior = held.get(node);
            return prior?.source === source
                ? prior
                : pipe(make({ node, source }), (parsed) => {
                      held.set(node, parsed);
                      return parsed;
                  });
        };
    }

    static verbatim(text: string, raw: { readonly raw: string; readonly value: string } | undefined): string {
        return raw?.value === text ? raw.raw : text;
    }

    // --- [POSITIONS]

    abstract get offset(): number;

    at({ start, end }: Span, edits: readonly Edit[] = []): { readonly node: N; readonly index: number; readonly endIndex: number; readonly fix?: FixObject } {
        const { node, offset } = this;
        return {
            node,
            index: offset + start,
            endIndex: offset + end,
            ...(edits.length > 0 && {
                fix: {
                    node,
                    apply: () => {
                        this.edit(edits);
                    },
                },
            }),
        };
    }

    // --- [FIXES]

    #applied: readonly Edit[] = [];

    protected abstract write(text: string): void;

    edit(edits: readonly Edit[]): void {
        const isBlocked = this.#applied.some((held) => edits.some(({ start, end }) => start < held.end && held.start < end));
        this.#applied = [...this.#applied, ...(isBlocked ? [] : edits)].toSorted((left, right) => left.start - right.start);
        this.write(this.#applied.reduceRight((text, { start, end, text: insert }) => `${text.slice(0, start)}${insert}${text.slice(end)}`, this.source));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Source };
