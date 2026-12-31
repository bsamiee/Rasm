import { isTokenWhitespace, tokenize } from '@csstools/css-tokenizer';
import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Function, Result } from 'effect';
import type { Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { NodeText } from '#/ast/node-text';
import { Nodes } from '#/ast/nodes';

// --- [VALUES] --------------------------------------------------------------------------

const DIRECTIONS = new Set(['ltr', 'rtl']);
const parser = selectorParser();

// --- [TYPES] ---------------------------------------------------------------------------

class Selector extends NodeText<Rule> {
    static readonly of = NodeText.cached((rule: Rule) => NodeText.verbatim(rule.selector, rule.raws.selector), Selector);

    readonly offset = 0;
    readonly #parsed = Result.try(() => parser.astSync(this.text));
    readonly #nested = Function.memoize((parent: selectorParser.Root) => Result.flatMap(this.#parsed, (own) => Result.try(() => resolveNestedSelector(own, parent))));
    readonly ast = Result.getOrUndefined(this.#parsed);

    get #resolution(): Result.Result<selectorParser.Root, unknown> {
        const owner = Nodes.owner(this.node);
        return owner === undefined ? this.#parsed : Result.flatMap(Selector.of(owner).#resolution, this.#nested);
    }

    get resolved(): selectorParser.Root | undefined {
        return Result.getOrUndefined(this.#resolution);
    }

    protected write(text: string): void {
        this.node.assign({ selector: text });
    }

    // --- [NODES]

    static nodes(container: selectorParser.Root | selectorParser.Selector | selectorParser.Pseudo | undefined): readonly selectorParser.Node[] {
        return (container?.nodes ?? []).flatMap((node) => (selectorParser.isContainer(node) ? [node, ...Selector.nodes(node)] : [node]));
    }

    static pseudoName({ value }: selectorParser.Pseudo): string {
        const colons = value.startsWith('::') ? 2 : 1;
        return `${value.slice(0, colons)}${Nodes.unescape(value.slice(colons)).toLowerCase()}`;
    }

    static isPseudo(...names: readonly string[]) {
        return (node: selectorParser.Container<string, selectorParser.Node> | selectorParser.Node | undefined): node is selectorParser.Pseudo => selectorParser.isPseudo(node) && names.includes(Selector.pseudoName(node));
    }

    static compound(node: selectorParser.Node): readonly selectorParser.Node[] {
        const parts = node.parent?.split(selectorParser.isCombinator) ?? [[node]];
        return parts.find((part) => part.includes(node))?.filter((item) => !selectorParser.isCombinator(item)) ?? [];
    }

    has(...pseudos: readonly string[]): boolean {
        const matches = Selector.isPseudo(...pseudos);
        return this.ast?.walkPseudos((pseudo) => !matches(pseudo)) === false;
    }

    // --- [IDENTITY]

    get canonical(): string {
        return normalize(String(this.resolved ?? this.node.selector));
    }

    families(pick: (node: selectorParser.Node) => { readonly wildcard: string; readonly variant: string | number } | undefined) {
        return Array.fromNullishOr(this.resolved)
            .filter(({ length }) => length === 1)
            .flatMap((ast) =>
                Selector.nodes(ast).flatMap((node, index) =>
                    Array.fromNullishOr(pick(node)).map(({ wildcard, variant }) => {
                        const copy = ast.clone();
                        Selector.nodes(copy)[index]?.replaceWith(selectorParser.tag({ value: wildcard, spaces: node.spaces }));
                        return { family: normalize(String(copy)), rule: this.node, variant, node, ast };
                    }),
                ),
            );
    }

    // --- [ELEMENTS]

    static holds(selector: string, element: string): boolean {
        const isListed = ({ nodes }: selectorParser.Root | selectorParser.Pseudo): boolean => nodes.some(({ nodes: [only, ...rest] }) => rest.length === 0 && ((Selector.isPseudo(element)(only) && only.length === 0) || (Selector.isPseudo(':is', ':where')(only) && isListed(only))));
        return isListed(parser.astSync(selector));
    }

    static #types(node: selectorParser.Node, scope?: ReadonlySet<string>): ReadonlySet<string> | undefined {
        const outer = selectorParser.isNesting(node) ? scope : undefined;
        const listed = Selector.isPseudo(':is', ':where')(node) ? Selector.#subjects(node.nodes, scope) : outer;
        return selectorParser.isTag(node) ? new Set([node.value.toLowerCase()]) : listed;
    }

    static #subjects(list: readonly selectorParser.Selector[], scope?: ReadonlySet<string>): ReadonlySet<string> | undefined {
        const subjects = list.map(({ nodes }) => common(nodes.slice(-1).flatMap((last) => Selector.compound(last).map((node) => Selector.#types(node, scope)))));
        return subjects.length > 0 && subjects.every((types) => types !== undefined) ? new Set(subjects.flatMap((types) => [...types])) : undefined;
    }

    static elements(node: selectorParser.Node, scope?: ReadonlySet<string>): ReadonlySet<string> | undefined {
        const compound = Selector.compound(node);
        const outer = node.parent?.parent;
        const isSubject = node.parent?.nodes.slice(-1).some((last) => compound.includes(last)) === true;
        return common([...compound.map((part) => Selector.#types(part, scope)), isSubject && Selector.isPseudo(':is', ':not', ':where')(outer) ? Selector.elements(outer, scope) : undefined]);
    }

    get subjects(): ReadonlySet<string> | undefined {
        const { resolved } = this;
        return resolved && Selector.#subjects(resolved.nodes);
    }

    // --- [CONTEXT]

    get refines(): boolean {
        return this.ast?.every((selector) => selector.some(selectorParser.isNesting) && !selector.some((node) => selectorParser.isCombinator(node) || selectorParser.isPseudoElement(node))) === true;
    }

    get isDirected(): boolean {
        const [direction, ...others] =
            this.resolved?.map(({ nodes }) =>
                String(nodes.slice(-1).flatMap(Selector.compound).find(Selector.isPseudo(':dir'))?.nodes)
                    .trim()
                    .toLowerCase(),
            ) ?? [];
        return direction !== undefined && DIRECTIONS.has(direction) && others.every((other) => other === direction);
    }

    descendsFrom(ancestor: Selector): boolean {
        const outer = ancestor.resolved?.nodes ?? [];
        const listed = outer.length > 1 ? [{ text: normalize(`:is(${outer.map((selector) => String(selector).trim()).join(',')})`), size: 1 }] : [];
        const enclosing = [...outer.map((selector) => ({ text: normalize(String(selector)), size: selector.length })), ...listed];
        return (
            this.resolved?.every(({ nodes }) => {
                const cuts = nodes.flatMap((node, index) => (selectorParser.isCombinator(node) ? [{ index, value: node.value }] : []));
                const column = cuts.findLastIndex(({ value }) => value === '||');
                return cuts.some(({ index, value }, position) => {
                    const start = (cuts[position - 1]?.index ?? -1) + 1;
                    return (
                        position > column &&
                        (value === ' ' || value === '>') &&
                        nodes.slice(start, index).some((_, offset) => {
                            const end = start + offset + 1;
                            return enclosing.some(({ text, size }) => normalize(nodes.slice(Math.max(0, end - size), end).join('')) === text);
                        })
                    );
                });
            }) === true
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const common = (types: readonly (ReadonlySet<string> | undefined)[]): ReadonlySet<string> | undefined => types.filter((names) => names !== undefined).reduce<ReadonlySet<string> | undefined>((shared, names) => shared?.intersection(names) ?? names, undefined);

const normalize = (text: string): string =>
    tokenize({ css: text })
        .map((token) => (isTokenWhitespace(token) ? ' ' : token[1]))
        .join('')
        .trim();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Selector };
