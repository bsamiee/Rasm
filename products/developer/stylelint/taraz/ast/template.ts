import { type ComponentValue, isFunctionNode, isTokenNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenAtKeyword, isTokenCloseParen } from '@csstools/css-tokenizer';
import type { Lexer } from 'css-tree';
import { Array, Data, Option } from 'effect';
import { Value } from '#/ast/value';

// --- [TYPES] ---------------------------------------------------------------------------

type Bindings = ReadonlyMap<string, { readonly nodes: readonly ComponentValue[]; readonly start: number; readonly end: number }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOLE = /@(?<type>[\w-]+)/u;
const ORDINAL = /\d+$/u;
const LEADING = /^\s*/u;

// --- [MODELS] --------------------------------------------------------------------------

class Template<M extends string> extends Data.Class<{
    readonly message: M;
    readonly find: readonly ComponentValue[];
    readonly parts: readonly string[];
}> {
    // --- [ROWS]

    static table<const M extends string>(rows: readonly { readonly message: M; readonly find: string; readonly replace: string }[]) {
        const templates = Map.groupBy(
            rows.map(({ message, find, replace }) => new Template({ message, find: Value.parse(find), parts: replace.split(HOLE) })),
            ({ find }) => Value.callee(find[0]),
        );
        return Object.assign((value: Value, node: ComponentValue, lexer: Lexer) => Array.findFirst([...(templates.get(Value.callee(node)) ?? []), ...(isFunctionNode(node) ? (templates.get(undefined) ?? []) : [])], (template) => template.#match(value, node, lexer)), {
            callees: templates
                .keys()
                .filter((name) => name !== undefined)
                .toArray(),
        });
    }

    // --- [MATCH]

    static #isSame(pattern: ComponentValue | undefined, node: ComponentValue | undefined): boolean {
        return pattern !== undefined && node !== undefined && Value.text([pattern]).toLowerCase() === Value.text([node]).toLowerCase();
    }

    static #bind([head, ...tail]: readonly ComponentValue[], target: readonly ComponentValue[], end: number, lexer: Lexer, held: Bindings): Option.Option<Bindings> {
        const at = target.findIndex((node) => !isWhiteSpaceOrCommentNode(node));
        const node = target[at];
        const hole = isTokenNode(head) && isTokenAtKeyword(head.value) ? head.value[4].value : undefined;
        const [only = target.length] = tail.length === 0 ? [] : [target.findIndex((item) => Template.#isSame(tail[0], item))];
        const stop = hole === undefined ? at + 1 : only;
        const nodes = Value.trim(target.slice(0, stop));
        const edge = target[stop] === undefined ? end : Value.span(target[stop]).start;
        const prior = held.get(hole ?? '');
        const isCall = isFunctionNode(head) && isFunctionNode(node) && Value.callee(head) === Value.callee(node) && isTokenCloseParen(node.endToken);
        const literal = isCall ? Template.#bind(Value.significant(head.value), node.value, node.endToken[2], lexer, held) : Option.liftPredicate(held, () => Template.#isSame(head, node));
        const bound =
            hole === undefined
                ? literal
                : Option.liftPredicate(new Map([...held, [hole, prior ?? { nodes, ...(nodes.length === 0 ? { start: edge, end: edge } : Value.span([...nodes])) }]]), () =>
                      prior === undefined ? hole === 'declaration-value' || (node !== undefined && Value.matches(lexer, hole.replace(ORDINAL, ''), nodes)) : Value.text(prior.nodes) === Value.text(nodes) && !Value.calls(nodes).some(Value.isCall('random')),
                  );
        return head === undefined ? Option.liftPredicate(held, () => at === -1) : Option.flatMap(bound, (bindings) => Template.#bind(tail, target.slice(stop), end, lexer, bindings));
    }

    #match({ source }: Value, node: ComponentValue, lexer: Lexer) {
        const span = Value.span(node);
        return Template.#bind(this.find, [node], span.end, lexer, new Map()).pipe(
            Option.map((bindings) => {
                const kept = this.parts.flatMap((part, index) => (index % 2 === 1 ? Array.fromNullishOr(bindings.get(part)) : []));
                const gaps = Array.zipWith([span.start, ...kept.map(({ end }) => end)], [...kept.map(({ start }) => start), span.end], (start, end) => ({ start, end, text: source.slice(start, end) }));
                const edits = Array.zipWith(
                    gaps,
                    this.parts.filter((_, index) => index % 2 === 0),
                    ({ start, end, text }, insert) => {
                        const shared = text.startsWith(insert) ? insert.length + (end === span.end ? 0 : (LEADING.exec(text.slice(insert.length))?.[0].length ?? 0)) : 0;
                        return { start: start + shared, end, text: insert.slice(shared) };
                    },
                ).filter(({ start, end, text }) => source.slice(start, end).trim() !== text);
                return { message: this.message, bindings, text: this.parts.map((part, index) => (index % 2 === 1 ? Value.text(bindings.get(part)?.nodes ?? []) : part)).join(''), edits: gaps.some(({ text }) => text.includes('/*')) ? [] : edits };
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Template };
