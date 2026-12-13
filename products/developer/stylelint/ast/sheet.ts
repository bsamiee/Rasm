import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import { isSimpleBlockNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenString, tokenize } from '@csstools/css-tokenizer';
import { parseFromTokens } from '@csstools/custom-function-parser';
import { type MediaFeature, parseCustomMedia } from '@csstools/media-query-list-parser';
import { Array, Chunk, Option, UndefinedOr } from 'effect';
import { AtRule, type ChildNode, type Container, Declaration, type Node, type Root, Rule } from 'postcss';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';

// --- [TYPES] ---------------------------------------------------------------------------

type Registration = { readonly name: string; readonly syntax: Option.Option<string>; readonly initialValue: Option.Option<Declaration>; readonly typed: boolean };
type Signature = { readonly name: string; readonly minArgs: number; readonly maxArgs: number };
type Registry = {
    readonly customProperties: ReadonlySet<string>;
    readonly registered: ReadonlyMap<string, Registration>;
    readonly customMedia: ReadonlySet<string>;
    readonly functions: ReadonlyMap<string, Signature>;
    readonly layers: { readonly declared: ReadonlySet<string>; readonly scopes: ReadonlySet<string> };
    readonly scrollStateContainer: boolean;
    readonly directionProperties: ReadonlySet<string>;
};
type MediaRead = { readonly node: AtRule | Declaration; readonly feature: MediaFeature };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINER_PROP = /^container(?:-type)?$/iu;
const MEDIA_PRELUDE = /^(?:custom-media|import|media)$/iu;
const MEDIA_FUNCTION = /media\(/iu;
const KEYFRAMES = /^(?:-[a-z]+-)?keyframes$/iu;
const layerCache = new WeakMap<Node, Option.Option<LayerName>>();
const mediaCache = new WeakMap<Root, readonly MediaRead[]>();
const selectorCache = new WeakMap<Root, ReadonlyMap<string, readonly Rule[]>>();
const indexCache = new WeakMap<Root, ReturnType<typeof build>>();
const referenceCache = new WeakMap<readonly Root[], Registry>();
const resolvedCache = new WeakMap<Root, WeakMap<readonly Root[], ReturnType<typeof lookup>>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsed = <A>(value: A | false): Option.Option<A> => Option.liftPredicate(value, (held): held is A => held !== false);

const at =
    (name: string) =>
    (node: Node): node is AtRule =>
        node instanceof AtRule && node.name.toLowerCase() === name;

const tree = (container: Container): readonly ChildNode[] => (container.nodes ?? []).flatMap((child) => ('nodes' in child && Array.isArray(child.nodes) ? [child, ...tree(child)] : [child]));

const ancestors = (node: Node): readonly Node[] => Array.unfold(node.parent, (current) => Option.map(Option.fromNullishOr(current), (held) => [held, held.parent] as const));

const declarations = (container: Container): readonly Declaration[] => (container.nodes ?? []).filter((child): child is Declaration => child instanceof Declaration);

const enclosing = (node: Node): readonly Rule[] => ancestors(node).filter((ancestor): ancestor is Rule => ancestor instanceof Rule);

const layerNames = (atRule: AtRule): readonly LayerName[] => parse(atRule.params);

const customFunction = (atRule: AtRule) => parsed(parseFromTokens(tokenize({ css: atRule.params })));

const layerOf = (node: Node): Option.Option<LayerName> =>
    layerCache.getOrInsertComputed(node, (current) =>
        UndefinedOr.match(current.parent, {
            onUndefined: Option.none,
            onDefined: (parent) => (at('layer')(parent) ? UndefinedOr.match(layerNames(parent)[0], { onUndefined: Option.none, onDefined: (own) => layerOf(parent).pipe(Option.match({ onNone: () => own, onSome: (prefix) => prefix.concat(own) }), Option.some) }) : layerOf(parent)),
        }),
    );

const layerSteps = (atRule: AtRule, name: LayerName): Array.NonEmptyReadonlyArray<string> =>
    Array.scan(
        name.segments(),
        Option.match(layerOf(atRule), { onNone: () => '', onSome: (parent) => parent.name() }),
        (path, segment) => (path.length === 0 ? segment : `${path}.${segment}`),
    );

const propertyName = (atRule: AtRule): Option.Option<string> => Array.findFirst(Value.of(atRule), (item) => Option.map(Value.dashed(item), ({ name }) => name));

const registration = (atRule: AtRule, name: string): Registration => {
    const descriptors = declarations(atRule);
    const syntax = Array.findFirst(descriptors, (decl) => decl.prop.toLowerCase() === 'syntax').pipe(Option.flatMap((decl) => Array.findFirst(Value.of(decl), (item) => (isTokenNode(item) && isTokenString(item.value) ? Option.some(item.value[4].value.trim()) : Option.none()))));
    return { name, syntax, initialValue: Array.findFirst(descriptors, (decl) => decl.prop.toLowerCase() === 'initial-value'), typed: Option.exists(syntax, (text) => text.length > 0 && text !== '*') };
};

const functionScope = (node: Node): ReadonlySet<string> =>
    new Set(
        ancestors(node)
            .filter(at('function'))
            .flatMap((atRule) => [
                ...Option.match(customFunction(atRule), { onNone: () => [], onSome: (fn) => fn.parameters.map((param) => param.getName()) }),
                ...declarations(atRule)
                    .filter((decl) => decl.prop.startsWith('--'))
                    .map((decl) => decl.prop),
            ]),
    );

const build = (sheet: Root) => {
    const buckets = Array.reduce(tree(sheet), { declarations: Chunk.empty<Declaration>(), rules: Chunk.empty<Rule>(), atRules: Chunk.empty<AtRule>(), containers: Chunk.of<Container>(sheet) }, (acc, child) => ({
        declarations: child instanceof Declaration ? Chunk.append(acc.declarations, child) : acc.declarations,
        rules: child instanceof Rule ? Chunk.append(acc.rules, child) : acc.rules,
        atRules: child instanceof AtRule ? Chunk.append(acc.atRules, child) : acc.atRules,
        containers: child instanceof Rule || child instanceof AtRule ? Chunk.append(acc.containers, child) : acc.containers,
    }));
    const declared = Chunk.toReadonlyArray(buckets.declarations);
    const rules = Chunk.toReadonlyArray(buckets.rules);
    const atRules = Chunk.toReadonlyArray(buckets.atRules);
    const registered = new Map(Array.getSomes(atRules.filter(at('property')).map((atRule) => Option.map(propertyName(atRule), (name) => [name, registration(atRule, name)] as const))));
    const order = atRules.filter((atRule) => at('layer')(atRule) && atRule.nodes === undefined).flatMap((atRule) => layerNames(atRule).map((name) => layerSteps(atRule, name)));
    const registry: Registry = {
        customProperties: new Set([...declared.filter((decl) => decl.prop.startsWith('--') && !ancestors(decl).some(at('function'))).map((decl) => decl.prop), ...registered.keys()]),
        registered,
        customMedia: new Set(Array.getSomes(atRules.filter(at('custom-media')).map((atRule) => Option.map(parsed(parseCustomMedia(atRule.params)), (media) => media.getName())))),
        functions: new Map(Array.getSomes(atRules.filter(at('function')).map((atRule) => Option.map(customFunction(atRule), (fn) => [fn.getName(), { name: fn.getName(), minArgs: fn.parameters.filter((param) => param.colon === null).length, maxArgs: fn.parameters.length }] as const)))),
        layers: { declared: new Set(order.flatMap((steps) => steps.slice(1))), scopes: new Set(order.flatMap((steps) => steps.slice(0, -1))) },
        scrollStateContainer: declared.some((decl) => CONTAINER_PROP.test(decl.prop) && Value.idents(decl).has('scroll-state')),
        directionProperties: new Set(declared.filter((decl) => decl.prop.startsWith('--') && decl.parent instanceof Rule && Option.isSome(Selector.direction(decl.parent))).map((decl) => decl.prop)),
    };
    return {
        declarations: declared,
        rules,
        atRules,
        containers: Chunk.toReadonlyArray(buckets.containers),
        registry,
        shadow: rules.some(Selector.isShadow),
        mediaFeatures: (): readonly MediaRead[] =>
            mediaCache.getOrInsertComputed(sheet, () => [
                ...atRules
                    .filter((atRule) => MEDIA_PRELUDE.test(atRule.name))
                    .flatMap((atRule) =>
                        Value.of(atRule)
                            .filter(isSimpleBlockNode)
                            .flatMap(Value.media)
                            .map((feature) => ({ node: atRule, feature })),
                    ),
                ...declared
                    .filter((decl) => MEDIA_FUNCTION.test(decl.value))
                    .flatMap((decl) => Value.collect(Value.of(decl), (node) => (Value.isCall('media')(node) ? { emit: Value.media(node), recurse: false } : {})).map((feature) => ({ node: decl, feature }))),
            ]),
        bySelector: (): ReadonlyMap<string, readonly Rule[]> => selectorCache.getOrInsertComputed(sheet, () => Map.groupBy(rules, Selector.canonical)),
    };
};

const index = (root: Root): ReturnType<typeof build> => indexCache.getOrInsertComputed(root, build);

const merge = (registries: readonly Registry[]): Registry => ({
    customProperties: new Set(Iterator.from(registries).flatMap((entry) => entry.customProperties)),
    registered: new Map(Iterator.from(registries).flatMap((entry) => entry.registered)),
    customMedia: new Set(Iterator.from(registries).flatMap((entry) => entry.customMedia)),
    functions: new Map(Iterator.from(registries).flatMap((entry) => entry.functions)),
    layers: { declared: new Set(Iterator.from(registries).flatMap((entry) => entry.layers.declared)), scopes: new Set(Iterator.from(registries).flatMap((entry) => entry.layers.scopes)) },
    scrollStateContainer: registries.some((entry) => entry.scrollStateContainer),
    directionProperties: new Set(Iterator.from(registries).flatMap((entry) => entry.directionProperties)),
});

const lookup = (registries: readonly Registry[]) => ({
    hasCustomProperty: (name: string): boolean => registries.some((entry) => entry.customProperties.has(name)),
    hasCustomMedia: (name: string): boolean => registries.some((entry) => entry.customMedia.has(name)),
    registration: (name: string): Option.Option<Registration> => Array.findFirst(registries, (entry) => Option.fromUndefinedOr(entry.registered.get(name))),
    signature: (name: string): Option.Option<Signature> => Array.findFirst(registries, (entry) => Option.fromUndefinedOr(entry.functions.get(name))),
    scrollStateContainer: registries.some((entry) => entry.scrollStateContainer),
    isDirectionProperty: (name: string): boolean => registries.some((entry) => entry.directionProperties.has(name)),
    unorderedLayer: (steps: Array.NonEmptyReadonlyArray<string>): Option.Option<string> =>
        Array.findFirst(Array.zip(steps, steps.slice(1)), ([scope, layer]) => registries.some((entry) => entry.layers.scopes.has(scope)) && !registries.some((entry) => entry.layers.declared.has(layer))).pipe(Option.map(([, layer]) => layer)),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Sheet = {
    index,
    resolve: (root: Root, referenceRoots: readonly Root[]): ReturnType<typeof lookup> =>
        resolvedCache.getOrInsertComputed(root, () => new WeakMap()).getOrInsertComputed(referenceRoots, (roots) => lookup([index(root).registry, referenceCache.getOrInsertComputed(roots, (entries) => merge(entries.map((entry) => index(entry).registry)))])),
    ancestors,
    owner: (node: Node): Option.Option<Rule> => Array.head(enclosing(node)),
    declarations,
    at,
    isKeyframes: (node: Node): node is AtRule => node instanceof AtRule && KEYFRAMES.test(node.name),
    layerNames,
    layerOf,
    layerSteps,
    isWithinLayer: (node: Node, layers: ReadonlySet<string>): boolean =>
        layerOf(node).pipe(
            Option.flatMap((layer) => Option.fromNullishOr(layer.segments()[0])),
            Option.exists((first) => layers.has(first.toLowerCase())),
        ),
    functionScope,
    propertyName,
    related: (rule: Rule): { readonly element: readonly Rule[]; readonly enclosing: readonly Rule[] } => {
        const chain = [rule, ...enclosing(rule)];
        const [same, outer] = Array.span(Array.zip(chain, [true, ...chain.map(Selector.refines)]), ([, reached]) => reached);
        const peers = (rules: readonly (readonly [Rule, boolean])[]): readonly Rule[] => [...new Set(rules.flatMap(([entry]) => index(entry.root()).bySelector().get(Selector.canonical(entry)) ?? [entry]))];
        const element = peers(same);
        const own = new Set(element);
        return { element, enclosing: peers(outer).filter((entry) => !own.has(entry)) };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sheet };
