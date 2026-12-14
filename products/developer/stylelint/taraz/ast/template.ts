import { type ComponentValue, isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenAtKeyword, isTokenCloseParen, isTokenComma } from '@csstools/css-tokenizer';
import type { Lexer } from 'css-tree';
import { Array, Data, Function, Option } from 'effect';
import { Value } from '#/ast/value';

// --- [TYPES] ---------------------------------------------------------------------------

type Binding = { readonly nodes: readonly ComponentValue[]; readonly start: number; readonly end: number };
type Bindings = ReadonlyMap<string, Binding>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOLE = /@(?<type>[\w-]+)/u;
const REST = 'declaration-value';
const COMMENT = '/*';

// --- [MODELS] --------------------------------------------------------------------------

class Template<M extends string> extends Data.Class<{
    readonly message: M;
    readonly find: ComponentValue | undefined;
    readonly parts: readonly string[];
    readonly where: (bindings: Bindings, lexer: Lexer) => boolean;
}> {
    // --- [ROWS]

    static table<const M extends string>(rows: readonly { readonly message: M; readonly find: string; readonly replace: string; readonly where?: Template<M>['where'] }[]) {
        const templates = Map.groupBy(
            rows.map(({ message, find, replace, where = Function.constTrue }) => new Template({ message, find: Value.parse(find)[0], parts: replace.split(HOLE), where })),
            ({ find }) => Value.callee(find),
        );
        return (value: Value, node: ComponentValue, lexer: Lexer) => Array.findFirst([...(templates.get(Value.callee(node)) ?? []), ...(isFunctionNode(node) ? (templates.get(undefined) ?? []) : [])], (template) => template.#match(value, node, lexer));
    }

    // --- [MATCH]

    static #hole(node: ComponentValue | undefined): string | undefined {
        return isTokenNode(node) && isTokenAtKeyword(node.value) ? node.value[4].value : undefined;
    }

    static #arguments(node: ComponentValue, arity: number): readonly Binding[] {
        const { value = [], endToken = undefined, name = undefined } = isFunctionNode(node) ? node : {};
        const commas = value.flatMap((item, index) => (isTokenNode(item) && isTokenComma(item.value) ? [index] : [])).slice(0, arity - 1);
        return name === undefined || endToken === undefined
            ? []
            : Array.zipWith([-1, ...commas], [...commas, value.length], (from, to) => {
                  const nodes = Value.trim(value.slice(from + 1, to));
                  const end = isTokenNode(value[to]) ? value[to].value[2] : endToken[2];
                  return { nodes, ...(nodes.length === 0 ? { start: end, end } : Value.span([...nodes])) };
              });
    }

    static #bind(pattern: ComponentValue | undefined, target: Binding, lexer: Lexer, held: Bindings): Option.Option<Bindings> {
        const hole = Template.#hole(pattern);
        const [only, ...others] = Value.significant(target.nodes);
        const prior = hole === undefined ? undefined : held.get(hole);
        const parameters = isFunctionNode(pattern) ? Value.args(pattern).map((nodes) => Value.significant(nodes)[0]) : [];
        const supplied = only === undefined || others.length > 0 || Value.callee(only) !== Value.callee(pattern) || !isFunctionNode(only) || !isTokenCloseParen(only.endToken) ? [] : Template.#arguments(only, Template.#hole(parameters.at(-1)) === REST ? parameters.length : Infinity);
        return hole === undefined
            ? Array.zip(parameters, supplied).reduce(
                  (bound, [parameter, argument]) => Option.flatMap(bound, (bindings) => Template.#bind(parameter, argument, lexer, bindings)),
                  Option.liftPredicate(held, () => supplied.length > 0 && supplied.length === parameters.length),
              )
            : Option.liftPredicate(new Map([...held, [hole, prior ?? target]]), () => (prior === undefined ? hole === REST || (only !== undefined && Value.matches(lexer, hole, target.nodes)) : Value.text(prior.nodes) === Value.text(target.nodes)));
    }

    #match({ source }: Value, node: ComponentValue, lexer: Lexer) {
        const span = Value.span(node);
        return Template.#bind(this.find, { nodes: [node], ...span }, lexer, new Map()).pipe(
            Option.filter((bindings) => this.where(bindings, lexer)),
            Option.map((bindings) => {
                const kept = this.parts.flatMap((part, index) => (index % 2 === 1 ? Array.fromNullishOr(bindings.get(part)) : []));
                const gaps = Array.zipWith([span.start, ...kept.map(({ end }) => end)], [...kept.map(({ start }) => start), span.end], (start, end) => ({ start, end }));
                const edits = Array.zipWith(
                    gaps,
                    this.parts.filter((_, index) => index % 2 === 0),
                    (gap, text) => ({ ...gap, text }),
                ).filter(({ start, end, text }) => source.slice(start, end) !== text);
                return { message: this.message, bindings, edits: edits.some(({ start, end }) => source.slice(start, end).includes(COMMENT)) ? [] : edits };
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Template };
