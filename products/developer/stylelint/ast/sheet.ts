import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import { isSimpleBlockNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenString, tokenize } from '@csstools/css-tokenizer';
import { parseFromTokens } from '@csstools/custom-function-parser';
import { type MediaFeature, parseCustomMedia } from '@csstools/media-query-list-parser';
import { Array, Data, Filter, Option } from 'effect';
import { AtRule, type ChildNode, Container, Declaration, type Node, type Root, Rule } from 'postcss';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINER_PROP = /^container(?:-type)?$/iu;
const MEDIA_PRELUDE = /^(?:custom-media|import|media)$/iu;
const MEDIA_FUNCTION = /media\(/iu;
const KEYFRAMES = /^(?:-[a-z]+-)?keyframes$/iu;

// --- [MODELS] --------------------------------------------------------------------------

class Registry extends Data.Class<{
    readonly customProperties: ReadonlySet<string>;
    readonly registered: ReadonlyMap<string, { readonly name: string; readonly syntax: Option.Option<string>; readonly initialValue: Option.Option<Declaration>; readonly typed: boolean }>;
    readonly customMedia: ReadonlySet<string>;
    readonly functions: ReadonlyMap<string, { readonly name: string; readonly minArgs: number; readonly maxArgs: number }>;
    readonly layers: { readonly declared: ReadonlySet<string>; readonly scopes: ReadonlySet<string> };
    readonly scrollStateContainer: boolean;
    readonly directionProperties: ReadonlySet<string>;
}> {
    // --- [CONSTRUCTION]

    static of(declarations: readonly Declaration[], atRules: readonly AtRule[]): Registry {
        const registered = new Map(
            Array.filterMap(
                atRules,
                Filter.fromPredicateOption((atRule) =>
                    Option.gen(function* () {
                        const property = yield* Option.liftPredicate(atRule, Sheet.at('property'));
                        const name = yield* Sheet.propertyName(property);
                        const descriptor = (key: string) => Array.findFirst(Sheet.declarations(property), (decl) => decl.prop.toLowerCase() === key);
                        const syntax = Option.flatMap(descriptor('syntax'), (decl) => Array.findFirst(Value.of(decl), (item) => (isTokenNode(item) && isTokenString(item.value) ? Option.some(item.value[4].value.trim()) : Option.none())));
                        return [name, { name, syntax, initialValue: descriptor('initial-value'), typed: Option.exists(syntax, (text) => text.length > 0 && text !== '*') }] as const;
                    }),
                ),
            ),
        );
        const order = atRules.filter((atRule) => Sheet.at('layer')(atRule) && atRule.nodes === undefined).flatMap((atRule) => Sheet.layerNames(atRule).map((name) => Sheet.layerSteps(atRule, name)));
        return new Registry({
            customProperties: new Set([...declarations.filter((decl) => decl.prop.startsWith('--') && !Sheet.ancestors(decl).some(Sheet.at('function'))).map((decl) => decl.prop), ...registered.keys()]),
            registered,
            customMedia: new Set(
                Array.filterMap(
                    atRules,
                    Filter.fromPredicateOption((atRule) =>
                        Option.liftPredicate(atRule, Sheet.at('custom-media')).pipe(
                            Option.flatMap((media) => parsed(parseCustomMedia(media.params))),
                            Option.map((media) => media.getName()),
                        ),
                    ),
                ),
            ),
            functions: new Map(
                Array.filterMap(
                    atRules,
                    Filter.fromPredicateOption((atRule) =>
                        Option.liftPredicate(atRule, Sheet.at('function')).pipe(
                            Option.flatMap(customFunction),
                            Option.map((fn) => [fn.getName(), { name: fn.getName(), minArgs: fn.parameters.filter((param) => param.colon === null).length, maxArgs: fn.parameters.length }] as const),
                        ),
                    ),
                ),
            ),
            layers: { declared: new Set(order.flatMap((steps) => steps.slice(1))), scopes: new Set(order.flatMap((steps) => steps.slice(0, -1))) },
            scrollStateContainer: declarations.some((decl) => CONTAINER_PROP.test(decl.prop) && Value.idents(decl).has('scroll-state')),
            directionProperties: new Set(declarations.filter((decl) => decl.prop.startsWith('--') && decl.parent instanceof Rule && Option.isSome(Selector.direction(decl.parent))).map((decl) => decl.prop)),
        });
    }

    static merge(registries: readonly Registry[]): Registry {
        const each = <A>(read: (entry: Registry) => Iterable<A>) => registries.values().flatMap(read);
        return new Registry({
            customProperties: new Set(each((entry) => entry.customProperties)),
            registered: new Map(each((entry) => entry.registered)),
            customMedia: new Set(each((entry) => entry.customMedia)),
            functions: new Map(each((entry) => entry.functions)),
            layers: { declared: new Set(each((entry) => entry.layers.declared)), scopes: new Set(each((entry) => entry.layers.scopes)) },
            scrollStateContainer: registries.some((entry) => entry.scrollStateContainer),
            directionProperties: new Set(each((entry) => entry.directionProperties)),
        });
    }

    // --- [QUERIES]

    hasCustomProperty(name: string): boolean {
        return this.customProperties.has(name);
    }

    hasCustomMedia(name: string): boolean {
        return this.customMedia.has(name);
    }

    isDirectionProperty(name: string): boolean {
        return this.directionProperties.has(name);
    }

    registration(name: string) {
        return Option.fromUndefinedOr(this.registered.get(name));
    }

    signature(name: string) {
        return Option.fromUndefinedOr(this.functions.get(name));
    }

    unorderedLayer(steps: Array.NonEmptyReadonlyArray<string>): Option.Option<string> {
        return Array.findFirst(Array.zip(steps, steps.slice(1)), ([scope, layer]) => this.layers.scopes.has(scope) && !this.layers.declared.has(layer)).pipe(Option.map(([, layer]) => layer));
    }
}

class Sheet extends Data.Class<{
    readonly declarations: readonly Declaration[];
    readonly rules: readonly Rule[];
    readonly atRules: readonly AtRule[];
    readonly containers: readonly Container[];
    readonly registry: Registry;
    readonly shadow: boolean;
}> {
    // --- [INDEX]

    static readonly #held = new WeakMap<Root, Sheet>();
    static readonly #references = new WeakMap<readonly Root[], Registry>();
    static readonly #resolved = new WeakMap<Root, WeakMap<readonly Root[], Registry>>();
    static readonly #media = new WeakMap<Sheet, readonly { readonly node: AtRule | Declaration; readonly feature: MediaFeature }[]>();
    static readonly #selectors = new WeakMap<Sheet, ReadonlyMap<string, readonly Rule[]>>();
    static readonly #layers = new WeakMap<Node, Option.Option<LayerName>>();

    static index(root: Root): Sheet {
        return Sheet.#held.getOrInsertComputed(root, (sheet) => {
            const nodes = Sheet.#tree(sheet);
            const declarations = nodes.filter((node): node is Declaration => node instanceof Declaration);
            const rules = nodes.filter((node): node is Rule => node instanceof Rule);
            const atRules = nodes.filter((node): node is AtRule => node instanceof AtRule);
            return new Sheet({
                declarations,
                rules,
                atRules,
                containers: [sheet, ...nodes.filter((node): node is AtRule | Rule => node instanceof Rule || node instanceof AtRule)],
                registry: Registry.of(declarations, atRules),
                shadow: rules.some(Selector.isShadow),
            });
        });
    }

    static resolve(root: Root, referenceRoots: readonly Root[]): Registry {
        return Sheet.#resolved.getOrInsertComputed(root, () => new WeakMap()).getOrInsertComputed(referenceRoots, (roots) => Registry.merge([Sheet.#references.getOrInsertComputed(roots, (entries) => Registry.merge(entries.map((entry) => Sheet.index(entry).registry))), Sheet.index(root).registry]));
    }

    mediaFeatures(): readonly { readonly node: AtRule | Declaration; readonly feature: MediaFeature }[] {
        return Sheet.#media.getOrInsertComputed(this, ({ atRules, declarations }) => [
            ...atRules
                .filter((atRule) => MEDIA_PRELUDE.test(atRule.name))
                .flatMap((atRule) =>
                    Value.of(atRule)
                        .filter(isSimpleBlockNode)
                        .flatMap(Value.media)
                        .map((feature) => ({ node: atRule, feature })),
                ),
            ...declarations.filter((decl) => MEDIA_FUNCTION.test(decl.value)).flatMap((decl) => Value.collect(Value.of(decl), (node) => (Value.isCall('media')(node) ? { emit: Value.media(node), recurse: false } : {})).map((feature) => ({ node: decl, feature }))),
        ]);
    }

    bySelector(): ReadonlyMap<string, readonly Rule[]> {
        return Sheet.#selectors.getOrInsertComputed(this, ({ rules }) => Map.groupBy(rules, Selector.canonical));
    }

    static #tree(container: Container): readonly ChildNode[] {
        return (container.nodes ?? []).flatMap((child) => (child instanceof Container ? [child, ...Sheet.#tree(child)] : [child]));
    }

    // --- [ANCESTRY]

    static ancestors(node: Node): readonly Node[] {
        return Array.unfold(node.parent, (current) => Option.map(Option.fromNullishOr(current), (held) => [held, held.parent] as const));
    }

    static owner(node: Node): Option.Option<Rule> {
        return Array.head(Sheet.#enclosing(node));
    }

    static declarations(container: Container): readonly Declaration[] {
        return (container.nodes ?? []).filter((child): child is Declaration => child instanceof Declaration);
    }

    static at(name: string) {
        return (node: Node): node is AtRule => node instanceof AtRule && node.name.toLowerCase() === name;
    }

    static isKeyframes(node: Node): node is AtRule {
        return node instanceof AtRule && KEYFRAMES.test(node.name);
    }

    static related(rule: Rule): { readonly element: readonly Rule[]; readonly enclosing: readonly Rule[] } {
        const chain = [rule, ...Sheet.#enclosing(rule)];
        const [same, outer] = Array.span(Array.zip(chain, [true, ...chain.map(Selector.refines)]), ([, reached]) => reached);
        const peers = (rules: readonly (readonly [Rule, boolean])[]): readonly Rule[] => [...new Set(rules.flatMap(([entry]) => Sheet.index(entry.root()).bySelector().get(Selector.canonical(entry)) ?? [entry]))];
        const element = peers(same);
        const own = new Set(element);
        return { element, enclosing: peers(outer).filter((entry) => !own.has(entry)) };
    }

    static #enclosing(node: Node): readonly Rule[] {
        return Sheet.ancestors(node).filter((ancestor): ancestor is Rule => ancestor instanceof Rule);
    }

    // --- [LAYERS]

    static layerNames(atRule: AtRule): readonly LayerName[] {
        return parse(atRule.params);
    }

    static layerOf(node: Node): Option.Option<LayerName> {
        return Sheet.#layers.getOrInsertComputed(node, (current) =>
            Option.flatMap(Option.fromNullishOr(current.parent), (parent) => (Sheet.at('layer')(parent) ? Option.map(Array.head(Sheet.layerNames(parent)), (own) => Option.match(Sheet.layerOf(parent), { onNone: () => own, onSome: (prefix) => prefix.concat(own) })) : Sheet.layerOf(parent))),
        );
    }

    static layerSteps(atRule: AtRule, name: LayerName): Array.NonEmptyReadonlyArray<string> {
        return Array.scan(name.segments(), Option.match(Sheet.layerOf(atRule), { onNone: () => '', onSome: (parent) => parent.name() }), (path, segment) => (path.length === 0 ? segment : `${path}.${segment}`));
    }

    static isWithinLayer(node: Node, layers: ReadonlySet<string>): boolean {
        return Sheet.layerOf(node).pipe(
            Option.flatMap((layer) => Array.head(layer.segments())),
            Option.exists((first) => layers.has(first.toLowerCase())),
        );
    }

    // --- [SCOPES]

    static functionScope(node: Node): ReadonlySet<string> {
        return new Set(
            Sheet.ancestors(node)
                .filter(Sheet.at('function'))
                .flatMap((atRule) => [
                    ...Option.toArray(customFunction(atRule)).flatMap((fn) => fn.parameters.map((param) => param.getName())),
                    ...Sheet.declarations(atRule)
                        .filter((decl) => decl.prop.startsWith('--'))
                        .map((decl) => decl.prop),
                ]),
        );
    }

    static propertyName(atRule: AtRule): Option.Option<string> {
        return Array.findFirst(Value.of(atRule), (item) => Option.map(Value.dashed(item), ({ name }) => name));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsed = <A>(value: A | false): Option.Option<A> => Option.liftPredicate(value, (held): held is A => held !== false);

const customFunction = (atRule: AtRule) => parsed(parseFromTokens(tokenize({ css: atRule.params })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sheet };
