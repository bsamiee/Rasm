import { isTokenWhitespace, tokenize } from '@csstools/css-tokenizer';
import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Option, Result, Schema } from 'effect';
import type { Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { NodeText } from '#/ast/node-text';
import { Nodes } from '#/ast/nodes';

// --- [VALUES] --------------------------------------------------------------------------

const parser = selectorParser();

// --- [TYPES] ---------------------------------------------------------------------------

class Selector extends NodeText<Rule> {
    static readonly #read = (rule: Rule): string => NodeText.verbatim(rule.selector, rule.raws.selector);
    static readonly of = NodeText.cached(Selector.#read, (fields): Selector => new Selector(fields));

    readonly ast = Result.getSuccess(Result.try(() => parser.astSync(this.text)));
    readonly offset = 0;
    #resolution?: { readonly parent: Option.Option<selectorParser.Root> | undefined; readonly ast: Option.Option<selectorParser.Root> };

    protected write(text: string): void {
        this.node.assign({ selector: text });
    }

    static #nest(own: Option.Option<selectorParser.Root>, parent: Option.Option<selectorParser.Root>): Option.Option<selectorParser.Root> {
        return Option.flatMap(Option.all([own, parent]), ([inner, outer]) => Result.getSuccess(Result.try(() => resolveNestedSelector(inner, outer))));
    }

    get resolved(): Option.Option<selectorParser.Root> {
        const parent = Option.map(Nodes.owner(this.node), (ancestor) => Selector.of(ancestor).resolved).pipe(Option.getOrUndefined);
        const held = this.#resolution;
        const current = held !== undefined && held.parent === parent ? held : { parent, ast: parent === undefined ? this.ast : Selector.#nest(this.ast, parent) };
        this.#resolution = current;
        return current.ast;
    }

    // --- [NODES]

    static nodes(container: selectorParser.Root | selectorParser.Selector | selectorParser.Pseudo): readonly selectorParser.Node[] {
        return container.nodes.flatMap((node) => (selectorParser.isContainer(node) ? [node, ...Selector.nodes(node)] : [node]));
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
        return parts.filter((part) => part.includes(node)).flatMap((part) => part.filter((item) => !selectorParser.isCombinator(item)));
    }

    has(...pseudos: readonly string[]): boolean {
        return Option.exists(this.ast, (ast) => Selector.nodes(ast).some(Selector.isPseudo(...pseudos)));
    }

    // --- [IDENTITY]

    get canonical(): string {
        return this.resolved.pipe(Option.match({ onNone: () => this.node.selector, onSome: String }), normalize);
    }

    descendsFrom(ancestor: Selector): boolean {
        return Option.exists(Option.all([this.resolved, ancestor.resolved]), ([inner, outer]) => {
            const enclosing = [...outer.nodes, ...(outer.nodes.length > 1 ? parser.astSync(`:is(${outer.map((selector) => selector.toString().trim()).join(',')})`).nodes : [])].map((selector) => ({ text: normalize(selector.toString()), size: selector.nodes.length }));
            return inner.nodes.every(({ nodes }) =>
                nodes.some(
                    (part, index) =>
                        selectorParser.isCombinator(part) &&
                        (part.value === ' ' || part.value === '>') &&
                        !nodes.slice(index).some((later) => selectorParser.isCombinator(later) && later.value === '||') &&
                        enclosing.some(({ text, size }) => {
                            const first = Math.max(0, nodes.slice(0, index).findLastIndex(selectorParser.isCombinator) + 2 - size);
                            return nodes.slice(first, index).some((_, shift) => first + shift + size <= index && normalize(nodes.slice(first + shift, first + shift + size).join('')) === text);
                        }),
                ),
            );
        });
    }

    families<V extends string | number>(pick: (node: selectorParser.Node) => Option.Option<{ readonly wildcard: string; readonly variant: V }>) {
        return Array.fromOption(this.resolved)
            .filter(({ length }) => length === 1)
            .flatMap((ast) =>
                Selector.nodes(ast).flatMap((node, index) =>
                    Array.fromOption(pick(node)).map(({ wildcard, variant }) => {
                        const copy = ast.clone();
                        Selector.nodes(copy)[index]?.replaceWith(selectorParser.tag({ value: wildcard, spaces: node.spaces }));
                        return { family: normalize(copy.toString()), rule: this.node, variant, node, ast };
                    }),
                ),
            );
    }

    // --- [ELEMENTS]

    static #types(node: selectorParser.Node, scope?: ReadonlySet<string>): ReadonlySet<string> | undefined {
        const outer = selectorParser.isNesting(node) ? scope : undefined;
        const matched = Selector.isPseudo(':is', ':where')(node) ? Selector.#subjects(node.nodes, scope) : outer;
        return selectorParser.isTag(node) ? new Set([node.value.toLowerCase()]) : matched;
    }

    static #subjects(list: readonly selectorParser.Selector[], scope?: ReadonlySet<string>): ReadonlySet<string> | undefined {
        const subjects = list.map(({ nodes }) =>
            common(
                nodes
                    .slice(-1)
                    .flatMap(Selector.compound)
                    .map((node) => Selector.#types(node, scope)),
            ),
        );
        return subjects.length > 0 && subjects.every((types) => types !== undefined) ? new Set(subjects.flatMap((types) => [...types])) : undefined;
    }

    get subjects(): ReadonlySet<string> | undefined {
        return this.resolved.pipe(
            Option.map(({ nodes }) => Selector.#subjects(nodes)),
            Option.getOrUndefined,
        );
    }

    static elements(node: selectorParser.Node, scope?: ReadonlySet<string>): ReadonlySet<string> | undefined {
        const compound = Selector.compound(node);
        const outer = node.parent?.parent;
        const isSubject = node.parent?.nodes.slice(-1).some((last) => compound.includes(last)) === true;
        return common([...compound.map((part) => Selector.#types(part, scope)), isSubject && Selector.isPseudo(':is', ':not', ':where')(outer) ? Selector.elements(outer, scope) : undefined]);
    }

    static holds(selector: string, element: string): boolean {
        const isListed = ({ nodes }: selectorParser.Root | selectorParser.Pseudo): boolean => nodes.some(({ nodes: [only, ...rest] }) => rest.length === 0 && ((Selector.isPseudo(element)(only) && only.length === 0) || (Selector.isPseudo(':is', ':where')(only) && isListed(only))));
        return isListed(parser.astSync(selector));
    }

    // --- [CONTEXT]

    get refines(): boolean {
        return Option.exists(this.ast, (ast) => ast.every((selector) => selector.some(selectorParser.isNesting) && !selector.some((node) => selectorParser.isCombinator(node) || selectorParser.isPseudoElement(node))));
    }

    get direction() {
        const directions = Array.fromOption(this.resolved).flatMap((ast) => ast.map(({ nodes }) => Array.findFirst(nodes.slice(-1).flatMap(Selector.compound), (node) => (Selector.isPseudo(':dir')(node) ? Option.liftPredicate(node.nodes.toString().trim().toLowerCase(), isDirection) : Option.none()))));
        return Option.flatMap(Option.all(directions), (found) => Option.filter(Array.head(found), (first) => found.every((direction) => direction === first)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDirection = Schema.is(Schema.Literals(['ltr', 'rtl']));
const common = (types: readonly (ReadonlySet<string> | undefined)[]): ReadonlySet<string> | undefined => types.filter((held) => held !== undefined).reduce<ReadonlySet<string> | undefined>((held, next) => held?.intersection(next) ?? next, undefined);

const normalize = (text: string): string =>
    tokenize({ css: text })
        .map((token) => (isTokenWhitespace(token) ? ' ' : token[1]))
        .join('')
        .trim();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Selector };
