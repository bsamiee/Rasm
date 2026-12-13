import { isTokenWhitespace, tokenize } from '@csstools/css-tokenizer';
import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Data, Match, Option, Predicate, pipe, Result, Schema } from 'effect';
import { type Node, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SHADOW_HINT = /:(?:host(?:-context)?|:slotted)/iu;
const SHADOW_PSEUDOS = new Set([':host', ':host-context', '::slotted']);

// --- [MODELS] --------------------------------------------------------------------------

const isDirection = Schema.is(Schema.Literals(['ltr', 'rtl']));

class Selector extends Data.Class<{ readonly rule: Rule; readonly ast: Option.Option<selectorParser.Root>; readonly resolved: Option.Option<selectorParser.Root> }> {
    // --- [PARSING]

    static readonly #parser = selectorParser();
    static readonly #held = new WeakMap<Rule, Map<string, Selector>>();

    static of(rule: Rule): Selector {
        return Selector.#held
            .getOrInsertComputed(rule, () => new Map())
            .getOrInsertComputed(Selector.#lineage(rule), () =>
                pipe(
                    Result.getSuccess(Result.try(() => Selector.#parser.astSync(rule.selector))),
                    (ast) =>
                        new Selector({
                            rule,
                            ast,
                            resolved: Option.match(Selector.#parent(rule), {
                                onNone: () => ast,
                                onSome: (parent) => Option.flatMap(Option.all([ast, Selector.of(parent).resolved]), ([own, outer]) => Result.getSuccess(Result.try(() => resolveNestedSelector(own, outer)))),
                            }),
                        }),
                ),
            );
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

    static #lineage(rule: Rule): string {
        return Option.match(Selector.#parent(rule), { onNone: () => rule.selector, onSome: (parent) => `${Selector.#lineage(parent)}{${rule.selector}` });
    }

    // --- [NODES]

    static nodes(ast: selectorParser.Root): readonly selectorParser.Node[] {
        return Selector.#flatten(ast.nodes);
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
            const enclosing = [
                ...outer.nodes.map((selector) => ({ text: Selector.#normalize(selector.toString()), size: selector.nodes.length })),
                ...(outer.nodes.length > 1 ? [{ text: Selector.#normalize(`:is(${outer.toString()})`), size: 1 }] : []),
            ];
            return inner.nodes.every((selector) =>
                selector.nodes.some(
                    (part, index, parts) => selectorParser.isCombinator(part) && (part.value === ' ' || part.value === '>')
                        && !parts.slice(index + 1).some((segment) => selectorParser.isCombinator(segment) && segment.value === '||')
                        && parts.slice(0, index).findLastIndex(selectorParser.isCombinator) < index
                        && enclosing.some(({ text, size }) => {
                            const compound = parts.slice(0, index).findLastIndex(selectorParser.isCombinator);
                            return parts.slice(Math.max(0, compound + 1 - size), index - size + 1).some((_, offset) => {
                                const start = Math.max(0, compound + 1 - size) + offset;
                                return Selector.#normalize(parts.slice(start, start + size).join('')) === text;
                            });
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
                        Option.fromNullishOr(selector.last).pipe(Option.flatMap((last) => Array.findFirst(Selector.compound(last), (node) => (selectorParser.isPseudo(node) && node.value.toLowerCase() === ':dir' ? Option.liftPredicate(node.nodes.toString().trim().toLowerCase(), isDirection) : Option.none())))),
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
        return SHADOW_HINT.test(rule.selector) && Selector.of(rule).pseudos.some((pseudo) => SHADOW_PSEUDOS.has(pseudo.value.toLowerCase()));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Selector };
