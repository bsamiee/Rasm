import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import { isFunctionNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenString } from '@csstools/css-tokenizer';
import { type CustomFunction, parseFromTokens } from '@csstools/custom-function-parser';
import { type CustomMedia, type MediaFeature, parseCustomMediaFromTokens } from '@csstools/media-query-list-parser';
import { Array, Data, Filter, HashSet, Match, Option } from 'effect';
import { AtRule, type ChildNode, Container, Declaration, type Node, type Root, Rule } from 'postcss';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINER_PROP = /^container(?:-type)?$/iu;
const MEDIA_PRELUDE = /^(?:custom-media|import|media)$/iu;
const MEDIA_FUNCTION = /media\(/iu;
const KEYFRAMES = /^(?:-[a-z]+-)?keyframes$/iu;
const SUBSTITUTIONS = new Set(['var', 'env', 'attr', 'if']);
const POSSIBLY_DISCRETE = new Set(['allow-discrete', 'inherit', 'revert', 'revert-layer']);

// --- [MODELS] --------------------------------------------------------------------------

class Registry extends Data.Class<{
    readonly customProperties: ReadonlySet<string>;
    readonly registered: ReadonlyMap<string, { readonly name: string; readonly syntax: Option.Option<string>; readonly initialValue: Option.Option<Declaration>; readonly typed: boolean }>;
    readonly customMedia: ReadonlySet<string>;
    readonly functions: ReadonlyMap<string, readonly CustomFunction[]>;
    readonly layers: { readonly declared: HashSet.HashSet<readonly string[]>; readonly scopes: HashSet.HashSet<readonly string[]> };
    readonly scrollStateContainer: boolean;
    readonly directionProperties: ReadonlySet<string>;
}> {
    // --- [CONSTRUCTION]

    static of(declarations: readonly Declaration[], atRules: readonly AtRule[]): Registry {
        const registered = new Map(
            atRules.filter(Sheet.at('property')).flatMap((property) => {
                const descriptors = Sheet.declarations(property);
                const syntax = Array.findFirst(descriptors, (decl) => decl.prop.toLowerCase() === 'syntax').pipe(Option.flatMap((decl) => Array.findFirst(Value.of(decl), (item) => (isTokenNode(item) && isTokenString(item.value) ? Option.some(item.value[4].value.trim()) : Option.none()))));
                const initialValue = Array.findFirst(descriptors, (decl) => decl.prop.toLowerCase() === 'initial-value');
                const typed = Option.exists(syntax, (text) => text.length > 0 && text !== '*');
                return Sheet.propertyNames(property).map((name) => [name, { name, syntax, initialValue, typed }] as const);
            }),
        );
        const order = atRules
            .filter((atRule) => Sheet.at('layer')(atRule) && atRule.nodes === undefined && Sheet.ancestors(atRule).every((ancestor) => ancestor.type === 'root' || (Sheet.at('layer')(ancestor) && ancestor.params.length > 0)))
            .flatMap((atRule) => Sheet.layerNames(atRule).map((name) => Sheet.layerSteps(atRule, name)));
        return new Registry({
            customProperties: new Set([
                ...declarations.values().flatMap((decl) =>
                    Option.match(Sheet.customProperty(decl), {
                        onNone: Array.empty,
                        onSome: (name) => (Option.isNone(Sheet.enclosingFunction(decl)) ? [name] : []),
                    }),
                ),
                ...registered.keys(),
            ]),
            registered,
            customMedia: new Set(
                Array.filterMap(
                    atRules,
                    Filter.fromPredicateOption((atRule) =>
                        Option.liftPredicate(atRule, Sheet.at('custom-media')).pipe(
                            Option.flatMap(Sheet.customMedia),
                            Option.map((media) => media.getName()),
                        ),
                    ),
                ),
            ),
            functions: Map.groupBy(
                atRules
                    .values()
                    .filter(Sheet.at('function'))
                    .flatMap((atRule) => Option.toArray(Sheet.signature(atRule))),
                (definition) => definition.getName(),
            ),
            layers: { declared: HashSet.fromIterable(order.values().flatMap((steps) => steps.slice(1).map(({ segments }) => segments))), scopes: HashSet.fromIterable(order.values().flatMap((steps) => steps.slice(0, -1).map(({ segments }) => segments))) },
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
            functions: Map.groupBy(new Map(each((entry) => entry.functions.values()).flatMap((definitions) => definitions.map((definition) => [definition.toString(), definition] as const))).values(), (definition) => definition.getName()),
            layers: { declared: HashSet.fromIterable(each((entry) => entry.layers.declared)), scopes: HashSet.fromIterable(each((entry) => entry.layers.scopes)) },
            scrollStateContainer: registries.some((entry) => entry.scrollStateContainer),
            directionProperties: new Set(each((entry) => entry.directionProperties)),
        });
    }

    // --- [QUERIES]

    isDirectionProperty(name: string): boolean {
        return this.directionProperties.has(name);
    }

    registration(name: string) {
        return Option.fromUndefinedOr(this.registered.get(name));
    }

    unorderedLayer(steps: ReturnType<typeof Sheet.layerSteps>): Option.Option<string> {
        return Array.findFirst(Array.zip(steps, steps.slice(1)), ([scope, layer]) => HashSet.has(this.layers.scopes, scope.segments) && !HashSet.has(this.layers.declared, layer.segments)).pipe(Option.map(([, layer]) => layer.label));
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
    static readonly #media = new WeakMap<Value, readonly MediaFeature[]>();
    static readonly #customMedia = new WeakMap<Value, Option.Option<CustomMedia>>();
    static readonly #selectors = new WeakMap<Sheet, ReadonlyMap<string, readonly Rule[]>>();
    static readonly #layers = new WeakMap<Node, Option.Option<LayerName>>();
    static readonly #signatures = new WeakMap<Value, Option.Option<CustomFunction>>();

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
        return [...this.atRules.filter(({ name }) => MEDIA_PRELUDE.test(name)), ...this.declarations.filter(({ value }) => MEDIA_FUNCTION.test(value) || value.includes('\\'))].flatMap((node) =>
            Sheet.#media.getOrInsertComputed(Value.parsed(node), ({ nodes }) => (node instanceof Declaration ? Value.collect(nodes, (part) => (Value.isCall('media')(part) ? { emit: Value.media(part), recurse: false } : {})) : Sheet.#mediaPrelude(node, nodes))).map((feature) => ({ node, feature })),
        );
    }

    static #mediaPrelude(node: AtRule, nodes: Value['nodes']): readonly MediaFeature[] {
        return Match.value(node.name.toLowerCase()).pipe(
            Match.when('custom-media', () => Option.toArray(Sheet.customMedia(node)).flatMap(Value.media)),
            Match.when('import', () => Value.media(Array.dropWhile(Value.significant(nodes).slice(1), (part) => Value.isCall('supports')(part) || Value.isCall('layer')(part) || Option.contains(Value.ident(part), 'layer')))),
            Match.orElse(() => Value.media(nodes)),
        );
    }

    static customMedia(atRule: AtRule): Option.Option<CustomMedia> {
        return Sheet.#customMedia.getOrInsertComputed(Value.parsed(atRule), ({ nodes }) => parsed(parseCustomMediaFromTokens(nodes.flatMap((node) => node.tokens()))));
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

    static transitions(declarations: readonly Declaration[]) {
        const effective = (longhand: string): Declaration | undefined => {
            const matching = declarations.filter(({ prop }) => prop.toLowerCase() === 'transition' || prop.toLowerCase() === longhand);
            return matching.findLast(({ important }) => important) ?? matching.at(-1);
        };
        return Array.fromNullishOr(effective('transition-property')).flatMap((node) => {
            const modes = Array.fromNullishOr(effective('transition-behavior')).flatMap((behavior) => Value.split(Value.of(behavior), 'comma'));
            return Value.split(Value.of(node), 'comma').map((tokens, index) => ({
                node,
                tokens,
                mayAllowDiscrete: modes.length > 0 && modes[index % modes.length]?.some((token) => Option.exists(Value.ident(token), (name) => POSSIBLY_DISCRETE.has(name)) || (isFunctionNode(token) && (SUBSTITUTIONS.has(token.getName().toLowerCase()) || token.getName().startsWith('--')))) === true,
            }));
        });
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

    static layerSteps(atRule: AtRule, name: LayerName) {
        const parent = Option.getOrUndefined(Sheet.layerOf(atRule));
        return Array.map(
            Array.prepend(
                name.segments().map((_, index) => {
                    const tail = name.slice(0, index + 1);
                    return parent?.concat(tail) ?? tail;
                }),
                parent,
            ),
            (layer) => ({ segments: layer?.segments() ?? [], label: layer?.name() ?? '' }),
        );
    }

    static isWithinLayer(node: Node, layers: ReadonlySet<string>): boolean {
        return Sheet.layerOf(node).pipe(
            Option.flatMap((layer) => Array.head(layer.segments())),
            Option.exists((first) => layers.has(first.toLowerCase())),
        );
    }

    // --- [SCOPES]

    static enclosingFunction(node: Node): Option.Option<AtRule> {
        return Array.findFirst(Sheet.ancestors(node), Sheet.at('function'));
    }

    static signature(atRule: AtRule): Option.Option<CustomFunction> {
        return Sheet.#signatures.getOrInsertComputed(Value.parsed(atRule), ({ nodes }) => parsed(parseFromTokens(nodes.flatMap((node) => node.tokens()))));
    }

    static functionScope(atRule: AtRule): ReadonlySet<string> {
        return new Set([...Option.toArray(Sheet.signature(atRule)).flatMap((fn) => fn.parameters.map((param) => param.getName())), ...Sheet.#tree(atRule).flatMap((child) => (child instanceof Declaration && Option.contains(Sheet.enclosingFunction(child), atRule) ? Option.toArray(Sheet.customProperty(child)) : []))]);
    }

    static customProperty(decl: Declaration): Option.Option<string> {
        return decl.prop.includes('\\') ? Array.findFirst(Value.parse(decl.prop), Value.dashed).pipe(Option.map(({ name }) => name)) : Option.liftPredicate(decl.prop, (name) => name.startsWith('--'));
    }

    static propertyNames(atRule: AtRule): readonly string[] {
        return Array.filterMap(
            Value.of(atRule),
            Filter.fromPredicateOption((item) => Option.map(Value.dashed(item), ({ name }) => name)),
        );
    }

    static propertyName(atRule: AtRule): Option.Option<string> {
        return Array.head(Sheet.propertyNames(atRule));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsed = <A>(value: A | false): Option.Option<A> => Option.liftPredicate(value, (held): held is A => held !== false);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sheet };
