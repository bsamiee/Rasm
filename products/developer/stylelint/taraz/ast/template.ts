import { type ComponentValue, isFunctionNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { isTokenAtKeyword, isTokenCloseParen, tokenize } from '@csstools/css-tokenizer';
import type { Lexer } from 'css-tree';
import { Array, Data, Option } from 'effect';
import { Value } from '#/ast/value';

// --- [TYPES] ---------------------------------------------------------------------------

type Bindings = ReadonlyMap<string, { readonly nodes: readonly ComponentValue[]; readonly start: number; readonly end: number }>;

class Template<M extends string> extends Data.Class<{ readonly message: M; readonly find: readonly ComponentValue[]; readonly literals: readonly string[]; readonly holes: readonly string[] }> {
    static table<const M extends string>(rows: readonly { readonly message: M; readonly find: string; readonly replace: string }[]) {
        const templates = Map.groupBy(
            rows.map(({ message, find, replace }) => {
                const holes = tokenize({ css: replace }).filter(isTokenAtKeyword);
                const literals = Array.zipWith([0, ...holes.map((token) => token[3] + 1)], [...holes.map((token) => token[2]), replace.length], (start, end) => replace.slice(start, end));
                return new Template({ message, find: Value.parse(find), literals, holes: holes.map((token) => token[4].value) });
            }),
            ({ find }) => Value.callee(find[0]),
        );
        return Object.assign(
            (value: Value, node: ComponentValue, lexer: Lexer) =>
                Array.findFirst(
                    [...new Set([Value.callee(node), undefined])].flatMap((callee) => templates.get(callee) ?? []),
                    (template) => template.#match(value, node, lexer),
                ),
            { callees: [...templates.keys()].filter((callee) => callee !== undefined) },
        );
    }

    // --- [MATCHING]

    static #isSame(left: ComponentValue, right: ComponentValue): boolean {
        return Value.canonical([left]).toLowerCase() === Value.canonical([right]).toLowerCase();
    }

    static #bind([head, ...tail]: readonly ComponentValue[], target: readonly ComponentValue[], end: number, lexer: Lexer, bindings: Bindings): Option.Option<Bindings> {
        const first = target.findIndex((node) => !isWhiteSpaceOrCommentNode(node));
        const [next] = tail;
        const hole = Value.token(head, isTokenAtKeyword)?.[4].value;
        const reach = next === undefined ? target.length : target.findIndex((node) => Template.#isSame(next, node));
        const stop = hole === undefined ? first + 1 : reach;
        const edge = target[stop] === undefined ? end : Value.span(target[stop]).start;
        const headBindings = hole === undefined ? Template.#literal(head, target[first], lexer, bindings) : Template.#fill(hole, target.slice(0, stop), edge, lexer, bindings);
        const rest = first === -1 ? Option.some(bindings) : Option.none();
        return head === undefined ? rest : Option.flatMap(headBindings, (nextBindings) => Template.#bind(tail, target.slice(stop), end, lexer, nextBindings));
    }

    static #literal(head: ComponentValue | undefined, node: ComponentValue | undefined, lexer: Lexer, bindings: Bindings): Option.Option<Bindings> {
        const isCall = isFunctionNode(head) && isFunctionNode(node) && Value.callee(head) === Value.callee(node) && isTokenCloseParen(node.endToken);
        const same = head !== undefined && node !== undefined && Template.#isSame(head, node) ? Option.some(bindings) : Option.none();
        return isCall ? Template.#bind(Value.significant(head.value), node.value, node.endToken[2], lexer, bindings) : same;
    }

    static #fill(hole: string, target: readonly ComponentValue[], edge: number, lexer: Lexer, bindings: Bindings): Option.Option<Bindings> {
        const nodes = Value.trim(target);
        const prior = bindings.get(hole);
        const isFirst = hole === 'declaration-value' || (target.some((node) => !isWhiteSpaceOrCommentNode(node)) && Value.matches(lexer, hole.replace(/(?<!\d)\d+$/v, ''), nodes));
        const isRepeat = prior !== undefined && Value.canonical(prior.nodes) === Value.canonical(nodes) && !Value.within(nodes).some(Value.isCall('random', 'random-item'));
        const span = nodes.length === 0 ? { start: edge, end: edge } : Value.span([...nodes]);
        return (prior === undefined ? isFirst : isRepeat) ? Option.some(new Map([...bindings, [hole, prior ?? { nodes, ...span }]])) : Option.none();
    }

    // --- [REWRITING]

    #match({ text: source }: Value, node: ComponentValue, lexer: Lexer) {
        const { start: from, end: to } = Value.span(node);
        return Template.#bind(this.find, [node], to, lexer, new Map()).pipe(
            Option.map((bindings) => {
                const fragments = this.holes.flatMap((hole) => Array.fromNullishOr(bindings.get(hole)));
                const gaps = Array.zipWith([from, ...fragments.map(({ end }) => end)], [...fragments.map(({ start }) => start), to], (start, end) => ({ start, end, text: source.slice(start, end) }));
                const edits = Array.zipWith(gaps, this.literals, ({ start, end, text }, literal) => {
                    const blank = end === to ? 0 : text.slice(literal.length).search(/\S|$/v);
                    const shared = text.startsWith(literal) ? literal.length + blank : 0;
                    return { start: start + shared, end, text: literal.slice(shared) };
                }).filter(({ start, end, text }) => source.slice(start, end).trim() !== text);
                return { message: this.message, bindings, text: String.raw({ raw: this.literals }, ...fragments.map(({ nodes }) => Value.canonical(nodes))), edits: gaps.some(({ text }) => text.includes('/*')) ? [] : edits };
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Template };
