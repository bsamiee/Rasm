import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import { isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent, isTokenString } from '@csstools/css-tokenizer';
import { parseFromTokens } from '@csstools/custom-function-parser';
import { parseCustomMedia } from '@csstools/media-query-list-parser';
import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Chunk, Filter, Function, Match, Option, Record, Result, UndefinedOr } from 'effect';
import { AtRule, type ChildNode, type Container, Declaration, type Node, type Root, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Values } from '#/ast/values';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTAINER_PROP = /^container(?:-type)?$/iu;
const SHADOW_HINT = /:(?:host(?:-context)?|:slotted)/iu;
const WHITESPACE = /\s+/gu;
const SHADOW_PSEUDOS = new Set([':host', ':host-context', '::slotted']);
const parser = selectorParser();

const layerCache = new WeakMap<Node, Option.Option<LayerName>>();
const selectorAstCache = new WeakMap<Rule, Option.Option<selectorParser.Root>>();
const resolvedSelectorCache = new WeakMap<Rule, Option.Option<selectorParser.Root>>();
const canonicalSelectorCache = new WeakMap<Rule, string>();
const byCanonicalCache = new WeakMap<Root, ReadonlyMap<string, readonly Rule[]>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectTree = (container: Container): readonly ChildNode[] => (container.nodes ?? []).flatMap((child) => ('nodes' in child && Array.isArray(child.nodes) ? [child, ...collectTree(child)] : [child]));

const ancestors = (node: Node): readonly Node[] => Array.unfold(node.parent, (current) => Option.map(Option.fromNullishOr(current), (held) => [held, held.parent] as const));

const ruleDeclarations = (container: Container): readonly Declaration[] => (container.nodes ?? []).filter((child): child is Declaration => child instanceof Declaration);

const isLayerAtRule = (node: Node): node is AtRule => node instanceof AtRule && node.name.toLowerCase() === 'layer';

const atRuleLayerNames = (atRule: AtRule): readonly LayerName[] => parse(atRule.params);

const parseCustomFn = (atRule: AtRule) => parseFromTokens(Values.tokenize(atRule.params));

const normalizeWs = (text: string): string => text.replaceAll(WHITESPACE, ' ').trim();

const layerOf = (node: Node): Option.Option<LayerName> =>
    layerCache.getOrInsertComputed(node, (current) =>
        UndefinedOr.match(current.parent, {
            onUndefined: Option.none,
            onDefined: (parent) => (isLayerAtRule(parent) ? UndefinedOr.match(atRuleLayerNames(parent)[0], { onUndefined: Option.none, onDefined: (own) => layerOf(parent).pipe(Option.match({ onNone: () => own, onSome: (prefix) => prefix.concat(own) }), Option.some) }) : layerOf(parent)),
        }),
    );

const propertyName = (atRule: AtRule): Option.Option<string> => Array.findFirst(Values.parseParams(atRule), (item) => (isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value.startsWith('--') ? Option.some(item.value[4].value) : Option.none()));

const parseSelector = (rule: Rule): Option.Option<selectorParser.Root> => selectorAstCache.getOrInsertComputed(rule, (target) => Result.try(() => parser.astSync(target.selector)).pipe(Result.getSuccess));

const flattenSelectorNodes = (items: readonly selectorParser.Node[]): readonly selectorParser.Node[] => items.flatMap((item) => ('nodes' in item && Array.isArray(item.nodes) ? [item, ...flattenSelectorNodes(item.nodes)] : [item]));

const selectorPseudos = (rule: Rule): readonly selectorParser.Pseudo[] => (rule.selector.includes(':') ? Option.match(parseSelector(rule), { onNone: Array.empty<selectorParser.Pseudo>, onSome: (ast) => flattenSelectorNodes(ast.nodes).filter((item): item is selectorParser.Pseudo => item.type === 'pseudo') }) : []);

const resolvedSelector = (rule: Rule): Option.Option<selectorParser.Root> =>
    resolvedSelectorCache.getOrInsertComputed(rule, (target) =>
        Option.match(
            Array.findFirst(ancestors(target), (ancestor): ancestor is Rule => ancestor instanceof Rule),
            {
                onNone: () => parseSelector(target),
                onSome: (parentRule) => Option.map(Option.all([parseSelector(target), resolvedSelector(parentRule)]), ([childAst, parentAst]) => resolveNestedSelector(childAst, parentAst)),
            },
        ),
    );

const canonicalSelector = (rule: Rule): string => canonicalSelectorCache.getOrInsertComputed(rule, (target) => resolvedSelector(target).pipe(Option.match({ onNone: () => target.selector, onSome: (ast) => ast.toString() }), normalizeWs));

const serializeSelectorChildren = Match.type<selectorParser.Node>().pipe(
    Match.when(
        (item): item is selectorParser.Pseudo => item.type === 'pseudo' && item.nodes.length > 0,
        (pseudo) => (target: selectorParser.Node, replacement: string) => `${pseudo.rawSpaceBefore}${pseudo.value}(${pseudo.nodes.map((child) => serializeSelectorNode(child, target, replacement)).join(',')})${pseudo.rawSpaceAfter}`,
    ),
    Match.when({ type: 'root' }, (rootNode) => (target: selectorParser.Node, replacement: string) => rootNode.nodes.map((child) => serializeSelectorNode(child, target, replacement)).join(',')),
    Match.when({ type: 'selector' }, (selectorNode) => (target: selectorParser.Node, replacement: string) => selectorNode.nodes.map((child) => serializeSelectorNode(child, target, replacement)).join('')),
    Match.orElse((leaf) => () => leaf.toString()),
);

const serializeSelectorNode = (node: selectorParser.Node, target: selectorParser.Node, replacement: string): string => (node === target ? `${node.rawSpaceBefore}${replacement}${node.rawSpaceAfter}` : serializeSelectorChildren(node)(target, replacement));

const buildIndex = (sheet: Root) => {
    const buckets = Array.reduce(collectTree(sheet), { declarations: Chunk.empty<Declaration>(), rules: Chunk.empty<Rule>(), atRules: Chunk.empty<AtRule>(), containers: Chunk.of<Container>(sheet) }, (acc, child) => ({
        declarations: child instanceof Declaration ? Chunk.append(acc.declarations, child) : acc.declarations,
        rules: child instanceof Rule ? Chunk.append(acc.rules, child) : acc.rules,
        atRules: child instanceof AtRule ? Chunk.append(acc.atRules, child) : acc.atRules,
        containers: child instanceof Rule || child instanceof AtRule ? Chunk.append(acc.containers, child) : acc.containers,
    }));
    const declarations = Chunk.toReadonlyArray(buckets.declarations);
    const rules = Chunk.toReadonlyArray(buckets.rules);
    const atRules = Chunk.toReadonlyArray(buckets.atRules);
    const containers = Chunk.toReadonlyArray(buckets.containers);

    const typedProperties = new Map(
        Array.filterMap(
            atRules,
            Filter.fromPredicateOption((atRule) =>
                (atRule.name.toLowerCase() === 'property' ? propertyName(atRule) : Option.none()).pipe(
                    Option.map((name) => {
                        const propDecls = ruleDeclarations(atRule);
                        const syntax = Array.findFirst(propDecls, (decl) => decl.prop.toLowerCase() === 'syntax').pipe(Option.flatMap((decl) => Array.findFirst(Values.tokenize(decl.value), (token) => (isTokenString(token) ? Option.some(token[4].value.trim()) : Option.none()))));
                        const initialValue = Array.findFirst(propDecls, (decl) => decl.prop.toLowerCase() === 'initial-value').pipe(Option.map((decl) => decl.value.trim()));
                        return [name, { name, syntax, initialValue, isTyped: Option.exists(syntax, (text) => text.length > 0 && text !== '*') }] as const;
                    }),
                ),
            ),
        ),
    );

    const customProperties = new Set<string>([...declarations.filter((decl) => decl.prop.startsWith('--') && !ancestors(decl).some((ancestor) => ancestor instanceof AtRule && ancestor.name.toLowerCase() === 'function')).map((decl) => decl.prop), ...typedProperties.keys()]);

    const customMedia = new Set<string>(
        atRules.flatMap((atRule) => {
            const parsed = atRule.name.toLowerCase() === 'custom-media' ? parseCustomMedia(atRule.params) : false;
            return parsed === false ? [] : [parsed.getName()];
        }),
    );

    const functions = new Map(
        atRules.flatMap((atRule) => {
            const parsed = atRule.name.toLowerCase() === 'function' ? parseCustomFn(atRule) : false;
            return parsed === false ? [] : [[parsed.getName(), { name: parsed.getName(), minArgs: parsed.parameters.filter((param) => param.colon === null).length, maxArgs: parsed.parameters.length }] as const];
        }),
    );

    const hasScrollStateContainer = declarations.some((decl) => CONTAINER_PROP.test(decl.prop) && decl.value.toLowerCase().includes('scroll-state') && Values.parseDecl(decl).some((item) => isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value.toLowerCase() === 'scroll-state'));
    const hasShadowScope = rules.some((rule) => SHADOW_HINT.test(rule.selector) && selectorPseudos(rule).some((pseudo) => SHADOW_PSEUDOS.has(pseudo.value.toLowerCase())));

    return { declarations, rules, atRules, containers, customProperties, typedProperties, customMedia, functions, hasScrollStateContainer, hasShadowScope, rulesByCanonicalSelector: () => byCanonicalCache.getOrInsertComputed(sheet, () => new Map(Record.toEntries(Array.groupBy(rules, canonicalSelector)))) };
};

const indexCache = new WeakMap<Root, ReturnType<typeof buildIndex>>();

const index = (root: Root) => indexCache.getOrInsertComputed(root, buildIndex);

// --- [COMPOSITION] ---------------------------------------------------------------------

const summarizeRefs = (entries: readonly ReturnType<typeof buildIndex>[]) => ({
    customProperties: new Set(Iterator.from(entries).flatMap((entry) => entry.customProperties)),
    customMedia: new Set(Iterator.from(entries).flatMap((entry) => entry.customMedia)),
    typedProperties: new Map(Iterator.from(entries).flatMap((entry) => entry.typedProperties)),
    functions: new Map(Iterator.from(entries).flatMap((entry) => entry.functions)),
    hasScrollStateContainer: entries.some((entry) => entry.hasScrollStateContainer),
});

const refSetCache = new WeakMap<readonly Root[], ReturnType<typeof summarizeRefs> & { readonly files: ReadonlySet<string> }>();

const buildResolved = (root: Root, referenceRoots: readonly Root[]) => {
    const own = index(root);
    const selfFile = root.source?.input.file;
    const cached = refSetCache.getOrInsertComputed(referenceRoots, (roots) => ({ files: new Set(Array.filterMap(roots, (ref) => Result.fromNullishOr(ref.source?.input.file, Function.constVoid))), ...summarizeRefs(roots.map(index)) }));
    const refs = selfFile !== undefined && cached.files.has(selfFile) ? summarizeRefs(referenceRoots.filter((ref) => ref !== root && ref.source?.input.file !== selfFile).map(index)) : cached;
    return {
        hasCustomProperty: (name: string): boolean => own.customProperties.has(name) || refs.customProperties.has(name),
        hasCustomMedia: (name: string): boolean => own.customMedia.has(name) || refs.customMedia.has(name),
        getTypedProperty: (name: string) => Option.fromNullishOr(own.typedProperties.get(name)).pipe(Option.orElse(() => Option.fromNullishOr(refs.typedProperties.get(name)))),
        getFunction: (name: string) => Option.fromNullishOr(own.functions.get(name)).pipe(Option.orElse(() => Option.fromNullishOr(refs.functions.get(name)))),
        hasScrollStateContainer: own.hasScrollStateContainer || refs.hasScrollStateContainer,
    };
};

const resolvedCache = new WeakMap<Root, WeakMap<readonly Root[], ReturnType<typeof buildResolved>>>();

const Sheet = {
    index,
    resolve: (root: Root, referenceRoots: readonly Root[]) => resolvedCache.getOrInsertComputed(root, () => new WeakMap()).getOrInsertComputed(referenceRoots, (roots) => buildResolved(root, roots)),
    ancestors,
    ruleDeclarations,
    isLayerAtRule,
    atRuleLayerNames,
    layerOf,
    isWithinLayer: (node: Node, topLayers: ReadonlySet<string>): boolean =>
        layerOf(node).pipe(
            Option.flatMap((layer) => Option.fromNullishOr(layer.segments()[0])),
            Option.exists((first) => topLayers.has(first.toLowerCase())),
        ),
    propertyName,
    functionScope: (node: Node): ReadonlySet<string> =>
        new Set(
            ancestors(node)
                .filter((ancestor): ancestor is AtRule => ancestor instanceof AtRule && ancestor.name.toLowerCase() === 'function')
                .flatMap((atRule) => {
                    const parsed = parseCustomFn(atRule);
                    return [
                        ...(parsed === false ? [] : parsed.parameters.map((param) => param.getName())),
                        ...ruleDeclarations(atRule)
                            .filter((decl) => decl.prop.startsWith('--'))
                            .map((decl) => decl.prop),
                    ];
                }),
        ),
    parseSelector,
    selectorNodes: (ast: selectorParser.Root): readonly selectorParser.Node[] => flattenSelectorNodes(ast.nodes),
    selectorPseudos,
    resolvedSelector,
    canonicalSelector,
    replaceSelectorNode: (ast: selectorParser.Root, target: selectorParser.Node, replacement: string): string => normalizeWs(serializeSelectorNode(ast, target, replacement)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sheet };
