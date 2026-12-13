import { isTokenIdent, isTokenWhitespace, tokenize } from '@csstools/css-tokenizer';
import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Data, Match, Option, Predicate, pipe, Result, Schema } from 'effect';
import { type Node, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHADOW_HINT = /:(?:host(?:-context)?|:slotted)|\\/iu;
const SHADOW_PSEUDOS = new Set([':host', ':host-context', '::slotted']);

// --- [MODELS] --------------------------------------------------------------------------

const isDirection = Schema.is(Schema.Literals(['ltr', 'rtl']));

class Selector extends Data.Class<{ readonly rule: Rule; readonly source: string; readonly ast: Option.Option<selectorParser.Root> }> {
    // --- [PARSING]

    static readonly #parser = selectorParser();
    static readonly #held = new WeakMap<Rule, Selector>();

    #resolution?: { readonly parent: Option.Option<selectorParser.Root> | undefined; readonly ast: Option.Option<selectorParser.Root> };

    static of(rule: Rule): Selector {
        const { selector } = rule.raws;
        const source = selector?.value === rule.selector ? selector.raw : rule.selector;
        const held = Selector.#held.get(rule);
        return held?.source === source
            ? held
            : pipe(new Selector({ rule, source, ast: Result.getSuccess(Result.try(() => Selector.#parser.astSync(source))) }), (parsed) => {
                  Selector.#held.set(rule, parsed);
                  return parsed;
              });
    }

    static parse(rule: Rule): Option.Option<selectorParser.Root> {
        return Selector.of(rule).ast;
    }

    static resolve(rule: Rule): Option.Option<selectorParser.Root> {
        return Selector.of(rule).resolved;
    }

    static #parent(node: Node): Option.Option<Rule> {
        return Option.flatMap(Option.fromNullishOr(node.parent), (parent) => (parent instanceof Rule ? Option.some(parent) : Selector.#parent(parent)));
    }

    get resolved(): Option.Option<selectorParser.Root> {
        const parent = Option.map(Selector.#parent(this.rule), Selector.resolve).pipe(Option.getOrUndefined);
        const held = this.#resolution;
        return held !== undefined && held.parent === parent
            ? held.ast
            : pipe(parent === undefined ? this.ast : Option.flatMap(Option.all([this.ast, parent]), ([own, outer]) => Result.getSuccess(Result.try(() => resolveNestedSelector(own, outer)))), (ast) => {
                  this.#resolution = { parent, ast };
                  return ast;
              });
    }

    // --- [NODES]

    static readonly #nodes = new WeakMap<selectorParser.Root, readonly selectorParser.Node[]>();

    static nodes(ast: selectorParser.Root): readonly selectorParser.Node[] {
        return Selector.#nodes.getOrInsertComputed(ast, (root) => Selector.#flatten(root.nodes));
    }

    static pseudoName({ value }: selectorParser.Pseudo): string {
        const colons = value.startsWith('::') ? 2 : 1;
        const [name] = value.includes('\\') ? tokenize({ css: value.slice(colons) }) : [];
        return isTokenIdent(name) ? `${value.slice(0, colons)}${name[4].value.toLowerCase()}` : value.toLowerCase();
    }

    static compound(node: selectorParser.Node): readonly selectorParser.Node[] {
        return Option.match(Option.fromNullishOr(node.parent), {
            onNone: () => [node],
            onSome: (parent) => pipe(parent.index(node), (at) => [...Array.takeWhile(parent.nodes.slice(0, at).toReversed(), Predicate.not(selectorParser.isCombinator)).toReversed(), node, ...Array.takeWhile(parent.nodes.slice(at + 1), Predicate.not(selectorParser.isCombinator))]),
        });
    }

    get pseudos(): readonly selectorParser.Pseudo[] {
        return Option.toArray(this.ast).flatMap((ast) => Selector.nodes(ast).filter(selectorParser.isPseudo));
    }

    static pseudos(rule: Rule): readonly selectorParser.Pseudo[] {
        return Selector.of(rule).pseudos;
    }

    static #flatten(items: readonly selectorParser.Node[]): readonly selectorParser.Node[] {
        return items.flatMap((item) => (selectorParser.isContainer(item) ? [item, ...Selector.#flatten(item.nodes)] : [item]));
    }

    // --- [REWRITES]

    static readonly #children = Match.fn((node: selectorParser.Node, _target: selectorParser.Node, _replacement: string) => node).pipe(
        Match.withReturnType<string>(),
        Match.when(
            (item): item is selectorParser.Pseudo => item.type === 'pseudo' && item.nodes.length > 0,
            (pseudo, _node, target, replacement) => `${pseudo.rawSpaceBefore}${pseudo.value}(${pseudo.nodes.map((child) => Selector.#replace(child, target, replacement)).join(',')})${pseudo.rawSpaceAfter}`,
        ),
        Match.when({ type: 'root' }, (root, _node, target, replacement) => root.nodes.map((child) => Selector.#replace(child, target, replacement)).join(',')),
        Match.when({ type: 'selector' }, (selector, _node, target, replacement) => selector.nodes.map((child) => Selector.#replace(child, target, replacement)).join('')),
        Match.orElse((leaf) => leaf.toString()),
    );

    static #replace(node: selectorParser.Node, target: selectorParser.Node, replacement: string): string {
        return node === target ? `${node.rawSpaceBefore}${replacement}${node.rawSpaceAfter}` : Selector.#children(node, target, replacement);
    }

    // --- [IDENTITY]

    get canonical(): string {
        return Selector.#normalize(Option.match(this.resolved, { onNone: () => this.rule.selector, onSome: (ast) => ast.toString() }));
    }

    static canonical(rule: Rule): string {
        return Selector.of(rule).canonical;
    }

    static descendsFrom(rule: Rule, ancestor: Rule): boolean {
        return Option.exists(Option.all([Selector.resolve(rule), Selector.resolve(ancestor)]), ([inner, outer]) => {
            const enclosing = [...outer.nodes.map((selector) => ({ text: Selector.#normalize(selector.toString()), size: selector.nodes.length })), ...(outer.nodes.length > 1 ? [{ text: Selector.#normalize(`:is(${outer.nodes.map((selector) => selector.toString().trim()).join(',')})`), size: 1 }] : [])];
            return inner.nodes.every((selector) =>
                selector.nodes.some(
                    (part, index, parts) =>
                        selectorParser.isCombinator(part) &&
                        (part.value === ' ' || part.value === '>') &&
                        !parts.slice(index + 1).some((segment) => selectorParser.isCombinator(segment) && segment.value === '||') &&
                        enclosing.some(({ text, size }) => {
                            const first = Math.max(0, parts.slice(0, index).findLastIndex(selectorParser.isCombinator) + 2 - size);
                            return parts
                                .keys()
                                .drop(first)
                                .take(Math.max(0, index - size + 1 - first))
                                .some((start) => Selector.#normalize(parts.slice(start, start + size).join('')) === text);
                        }),
                ),
            );
        });
    }

    static families<V extends string | number>(rule: Rule, pick: (node: selectorParser.Node) => Option.Option<{ readonly wildcard: string; readonly variant: V }>) {
        return Option.toArray(Selector.resolve(rule)).flatMap((ast) =>
            ast.nodes.length === 1
                ? Selector.nodes(ast).flatMap((node) =>
                      pick(node).pipe(
                          Option.map(({ wildcard, variant }) => ({ family: Selector.#normalize(Selector.#replace(ast, node, wildcard)), variant, node, ast })),
                          Option.toArray,
                      ),
                  )
                : [],
        );
    }

    static #normalize(text: string): string {
        return tokenize({ css: text })
            .map((token) => (isTokenWhitespace(token) ? ' ' : token[1]))
            .join('')
            .trim();
    }

    // --- [CONTEXT]

    get refines(): boolean {
        return Option.exists(this.ast, (ast) => ast.nodes.every((selector) => selector.nodes.some(selectorParser.isNesting) && !selector.nodes.some((node) => selectorParser.isCombinator(node) || selectorParser.isPseudoElement(node))));
    }

    static refines(rule: Rule): boolean {
        return Selector.of(rule).refines;
    }

    get direction() {
        return this.resolved.pipe(
            Option.flatMap(({ nodes }) =>
                Option.all(
                    nodes.map((selector) =>
                        Option.fromNullishOr(selector.last).pipe(Option.flatMap((last) => Array.findFirst(Selector.compound(last), (node) => (selectorParser.isPseudo(node) && Selector.pseudoName(node) === ':dir' ? Option.liftPredicate(node.nodes.toString().trim().toLowerCase(), isDirection) : Option.none())))),
                    ),
                ),
            ),
            Option.flatMap((directions) => Option.filter(Array.head(directions), (first) => directions.every((direction) => direction === first))),
        );
    }

    static direction(rule: Rule) {
        return Selector.of(rule).direction;
    }

    static isShadow(rule: Rule): boolean {
        return SHADOW_HINT.test(rule.selector) && Selector.pseudos(rule).some((pseudo) => SHADOW_PSEUDOS.has(Selector.pseudoName(pseudo)));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Selector };
