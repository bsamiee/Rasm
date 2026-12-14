import { isTokenIdent, isTokenWhitespace, tokenize } from '@csstools/css-tokenizer';
import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Option, Predicate, pipe, Result, Schema } from 'effect';
import type { AtRule, Declaration, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Source } from '#/ast/source';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHADOW_PSEUDOS = new Set([':host', ':host-context', '::slotted']);
const DIRECTION = new Set([':dir']);
const DESCENT = new Set([' ', '>']);
const parser = selectorParser();

// --- [MODELS] --------------------------------------------------------------------------

const isDirection = Schema.is(Schema.Literals(['ltr', 'rtl']));

class Selector extends Source<Rule> {
    // --- [PARSING]

    static readonly #read = (rule: Rule): string => Source.verbatim(rule.selector, rule.raws.selector);
    static readonly of = Source.cached(Selector.#read, (fields): Selector => new Selector(fields));

    readonly ast = Result.getSuccess(Result.try(() => parser.astSync(this.source)));
    readonly offset = 0;
    #resolution?: { readonly parent: Option.Option<selectorParser.Root> | undefined; readonly ast: Option.Option<selectorParser.Root> };

    protected get text(): string {
        return Selector.#read(this.node);
    }

    protected set text(next: string) {
        this.node.assign({ selector: next });
    }

    static owner({ parent }: AtRule | Declaration | Rule): Option.Option<Rule> {
        return parent?.type === 'atrule' ? Selector.owner(parent) : Option.liftPredicate(parent, (node) => node?.type === 'rule');
    }

    get resolved(): Option.Option<selectorParser.Root> {
        const parent = Option.map(Selector.owner(this.node), (ancestor) => Selector.of(ancestor).resolved).pipe(Option.getOrUndefined);
        const held = this.#resolution;
        return held !== undefined && held.parent === parent
            ? held.ast
            : pipe(parent === undefined ? this.ast : Option.flatMap(Option.all([this.ast, parent]), ([own, outer]) => Result.getSuccess(Result.try(() => resolveNestedSelector(own, outer)))), (ast) => {
                  this.#resolution = { parent, ast };
                  return ast;
              });
    }

    // --- [NODES]

    static nodes(container: selectorParser.Root | selectorParser.Selector | selectorParser.Pseudo): readonly selectorParser.Node[] {
        return container.nodes.flatMap((node) => (selectorParser.isContainer(node) ? [node, ...Selector.nodes(node)] : [node]));
    }

    static pseudoName({ value }: selectorParser.Pseudo): string {
        const colons = value.startsWith('::') ? 2 : 1;
        const [name] = value.includes('\\') ? tokenize({ css: value.slice(colons) }) : [];
        return isTokenIdent(name) ? `${value.slice(0, colons)}${name[4].value.toLowerCase()}` : value.toLowerCase();
    }

    static isPseudo(node: selectorParser.Container<string, selectorParser.Node> | selectorParser.Node | undefined, names: ReadonlySet<string>): node is selectorParser.Pseudo {
        return selectorParser.isPseudo(node) && names.has(Selector.pseudoName(node));
    }

    static compound(node: selectorParser.Node): readonly selectorParser.Node[] {
        const at = node.parent?.index(node) ?? 0;
        const siblings = node.parent?.nodes ?? [node];
        return siblings.slice(siblings.slice(0, at).findLastIndex(selectorParser.isCombinator) + 1, Option.getOrUndefined(Array.findFirstIndex(siblings, (part, index) => index > at && selectorParser.isCombinator(part))));
    }

    has(names: ReadonlySet<string>): boolean {
        return Option.exists(this.ast, (ast) => Selector.nodes(ast).some((node) => Selector.isPseudo(node, names)));
    }

    // --- [IDENTITY]

    get canonical(): string {
        return normalize(Option.match(this.resolved, { onNone: () => this.node.selector, onSome: String }));
    }

    descendsFrom(ancestor: Selector): boolean {
        return Option.exists(Option.all([this.resolved, ancestor.resolved]), ([inner, outer]) => {
            const enclosing = [...outer.nodes, ...(outer.nodes.length > 1 ? parser.astSync(`:is(${outer.map((selector) => selector.toString().trim()).join(',')})`).nodes : [])].map((selector) => ({ text: normalize(selector.toString()), size: selector.nodes.length }));
            return inner.nodes.every(({ nodes: parts }) =>
                parts.some(
                    (part, index) =>
                        selectorParser.isCombinator(part) &&
                        DESCENT.has(part.value) &&
                        !parts.slice(index).some((later) => selectorParser.isCombinator(later) && later.value === '||') &&
                        enclosing.some(({ text, size }) => {
                            const first = Math.max(0, parts.slice(0, index).findLastIndex(selectorParser.isCombinator) + 2 - size);
                            return parts.slice(first, index).some((_, shift) => first + shift + size <= index && normalize(parts.slice(first + shift, first + shift + size).join('')) === text);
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

    // --- [CONTEXT]

    get refines(): boolean {
        return Option.exists(this.ast, (ast) => ast.every((selector) => selector.some(selectorParser.isNesting) && !selector.some((node) => selectorParser.isCombinator(node) || selectorParser.isPseudoElement(node))));
    }

    get direction() {
        const directions = Array.fromOption(this.resolved).flatMap((ast) => ast.map(({ last }) => Array.findFirst(last === undefined ? [] : Selector.compound(last), (node) => (Selector.isPseudo(node, DIRECTION) ? Option.liftPredicate(node.nodes.toString().trim().toLowerCase(), isDirection) : Option.none()))));
        return Option.flatMap(Option.all(directions), (found) => Option.filter(Array.head(found), (first) => found.every((direction) => direction === first)));
    }

    static isShadow(rule: Rule): boolean {
        return rule.selector.includes(':') && Selector.of(rule).has(SHADOW_PSEUDOS);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalize = (text: string): string =>
    tokenize({ css: text })
        .map((token) => (isTokenWhitespace(token) ? ' ' : token[1]))
        .join('')
        .trim();

// --- [EXPORTS] -------------------------------------------------------------------------

export { Selector };
