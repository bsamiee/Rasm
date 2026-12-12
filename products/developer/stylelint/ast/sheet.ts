import { type LayerName, parse } from '@csstools/cascade-layer-name-parser';
import { isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent, isTokenString } from '@csstools/css-tokenizer';
import { parseFromTokens } from '@csstools/custom-function-parser';
import { parseCustomMedia } from '@csstools/media-query-list-parser';
import { resolveNestedSelector } from '@csstools/selector-resolve-nested';
import { Array, Match, Option, Record, Result } from 'effect';
import { AtRule, type ChildNode, type Container, Declaration, type Node, type Root, Rule } from 'postcss';
import selectorParser from 'postcss-selector-parser';
import { Values } from '#/ast/values';

// --- [TYPES] ---------------------------------------------------------------------------

type TypedProperty = {
    readonly name: string;
    readonly syntax: Option.Option<string>;
    readonly initialValue: Option.Option<string>;
    readonly isTyped: boolean;
};

type CustomFunctionSignature = {
    readonly name: string;
    readonly minArgs: number;
    readonly maxArgs: number;
};

type SheetIndex = {
    readonly declarations: readonly Declaration[];
    readonly rules: readonly Rule[];
    readonly atRules: readonly AtRule[];
    readonly containers: readonly Container[];
    readonly customProperties: ReadonlySet<string>;
    readonly typedProperties: ReadonlyMap<string, TypedProperty>;
    readonly customMedia: ReadonlySet<string>;
    readonly functions: ReadonlyMap<string, CustomFunctionSignature>;
    readonly hasScrollStateContainer: boolean;
    readonly hasShadowScope: boolean;
    readonly rulesByCanonicalSelector: () => ReadonlyMap<string, readonly Rule[]>;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const LAYER_AT_RULE = /^layer$/iu;
const FUNCTION_AT_RULE = /^function$/iu;
const PROPERTY_AT_RULE = /^property$/iu;
const CUSTOM_MEDIA_AT_RULE = /^custom-media$/iu;
const CONTAINER_PROP = /^container(?:-type)?$/iu;
const SHADOW_HINT = /:(?:host(?:-context)?|:slotted)/iu;
const SHADOW_PSEUDOS = new Set([':host', ':host-context', '::slotted']);
const parser = selectorParser();

const indexCache = new WeakMap<Root, SheetIndex>();
const layerCache = new WeakMap<Node, Option.Option<LayerName>>();
const selectorAstCache = new WeakMap<Rule, Option.Option<selectorParser.Root>>();
const resolvedSelectorCache = new WeakMap<Rule, Option.Option<selectorParser.Root>>();
const canonicalSelectorCache = new WeakMap<Rule, string>();
const byCanonicalCache = new WeakMap<Root, ReadonlyMap<string, readonly Rule[]>>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectTree = (container: Container): readonly ChildNode[] => (container.nodes ?? []).flatMap((child) => ('nodes' in child && Array.isArray(child.nodes) ? [child, ...collectTree(child)] : [child]));

const ancestors = (node: Node): readonly Node[] => Array.unfold(node.parent, (current) => Option.map(Option.fromNullishOr(current), (held) => [held, held.parent] as const));

const ruleDeclarations = (container: Container): readonly Declaration[] => (container.nodes ?? []).filter((child): child is Declaration => child instanceof Declaration);

const isLayerAtRule = (node: Node): node is AtRule => node instanceof AtRule && LAYER_AT_RULE.test(node.name);

const atRuleLayerNames = (atRule: AtRule): readonly LayerName[] => parse(atRule.params);

const layerOf = (node: Node): Option.Option<LayerName> =>
    layerCache.getOrInsertComputed(node, (current) =>
        Option.fromNullishOr(current.parent).pipe(
            Option.flatMap((parent) => {
                const parentLayer = layerOf(parent);
                return isLayerAtRule(parent) ? Option.fromNullishOr(atRuleLayerNames(parent)[0]).pipe(Option.map((own) => Option.match(parentLayer, { onNone: () => own, onSome: (prefix) => prefix.concat(own) }))) : parentLayer;
            }),
        ),
    );

const propertyName = (atRule: AtRule): Option.Option<string> => Array.findFirst(Values.parse(atRule.params), (item) => (isTokenNode(item) && isTokenIdent(item.value) && item.value[4].value.startsWith('--') ? Option.some(item.value[4].value) : Option.none()));

const parseSelector = (rule: Rule): Option.Option<selectorParser.Root> => selectorAstCache.getOrInsertComputed(rule, (target) => Result.try(() => parser.astSync(target.selector)).pipe(Result.getSuccess));

const flattenSelectorNodes = (items: readonly selectorParser.Node[]): readonly selectorParser.Node[] => items.flatMap((item) => ('nodes' in item && Array.isArray(item.nodes) ? [item, ...flattenSelectorNodes(item.nodes)] : [item]));

const selectorPseudos = (rule: Rule): readonly selectorParser.Pseudo[] =>
    rule.selector.includes(':')
        ? parseSelector(rule).pipe(
              Option.map((ast) => flattenSelectorNodes(ast.nodes).filter((item): item is selectorParser.Pseudo => item.type === 'pseudo')),
              Option.getOrElse(Array.empty<selectorParser.Pseudo>),
          )
        : [];

const resolvedSelector = (rule: Rule): Option.Option<selectorParser.Root> =>
    resolvedSelectorCache.getOrInsertComputed(rule, (target) => {
        const enclosingRule = Array.findFirst(ancestors(target), (ancestor) => (ancestor instanceof Rule ? Option.some(ancestor) : Option.none()));
        return Option.match(enclosingRule, {
            onNone: () => parseSelector(target),
            onSome: (parentRule) => Option.flatMap(resolvedSelector(parentRule), (parentAst) => Option.map(parseSelector(target), (childAst) => resolveNestedSelector(childAst, parentAst))),
        });
    });

const canonicalSelector = (rule: Rule): string =>
    canonicalSelectorCache.getOrInsertComputed(rule, (target) =>
        resolvedSelector(target).pipe(
            Option.map((ast) => ast.toString().replaceAll(/\s+/gu, ' ').trim()),
            Option.getOrElse(() => target.selector.replaceAll(/\s+/gu, ' ').trim()),
        ),
    );

const serializeSelectorNode = (node: selectorParser.Node, target: selectorParser.Node, replacement: string): string =>
    node === target
        ? `${node.rawSpaceBefore}${replacement}${node.rawSpaceAfter}`
        : Match.value(node).pipe(
              Match.when(
                  (item): item is selectorParser.Pseudo => item.type === 'pseudo' && item.nodes.length > 0,
                  (pseudo) => `${pseudo.rawSpaceBefore}${pseudo.value}(${pseudo.nodes.map((child) => serializeSelectorNode(child, target, replacement)).join(',')})${pseudo.rawSpaceAfter}`,
              ),
              Match.when({ type: 'root' }, (rootNode) => rootNode.nodes.map((child) => serializeSelectorNode(child, target, replacement)).join(',')),
              Match.when({ type: 'selector' }, (selectorNode) => selectorNode.nodes.map((child) => serializeSelectorNode(child, target, replacement)).join('')),
              Match.orElse((leaf) => leaf.toString()),
          );

const index = (root: Root): SheetIndex =>
    indexCache.getOrInsertComputed(root, (sheet) => {
        const allNodes = collectTree(sheet);
        const declarations = allNodes.filter((child): child is Declaration => child instanceof Declaration);
        const rules = allNodes.filter((child): child is Rule => child instanceof Rule);
        const atRules = allNodes.filter((child): child is AtRule => child instanceof AtRule);
        const containers: readonly Container[] = [sheet, ...allNodes.filter((child): child is Rule | AtRule => child instanceof Rule || child instanceof AtRule)];

        const typedProperties = new Map(
            atRules
                .filter((atRule) => PROPERTY_AT_RULE.test(atRule.name))
                .flatMap((atRule) =>
                    Option.toArray(
                        propertyName(atRule).pipe(
                            Option.map((name) => {
                                const propDecls = ruleDeclarations(atRule);
                                const syntax = Array.findFirst(propDecls, (decl) => (/^syntax$/iu.test(decl.prop) ? Option.some(decl) : Option.none())).pipe(Option.flatMap((decl) => Array.findFirst(Values.tokenize(decl.value), (token) => (isTokenString(token) ? Option.some(token[4].value.trim()) : Option.none()))));
                                const initialValue = Array.findFirst(propDecls, (decl) => (/^initial-value$/iu.test(decl.prop) ? Option.some(decl.value.trim()) : Option.none()));
                                const isTyped = Option.exists(syntax, (text) => text.length > 0 && text !== '*');
                                return [name, { name, syntax, initialValue, isTyped }] as const;
                            }),
                        ),
                    ),
                ),
        );

        const customProperties = new Set<string>([...declarations.filter((decl) => decl.prop.startsWith('--') && !ancestors(decl).some((ancestor) => ancestor instanceof AtRule && FUNCTION_AT_RULE.test(ancestor.name))).map((decl) => decl.prop), ...typedProperties.keys()]);

        const customMedia = new Set<string>(
            atRules
                .filter((atRule) => CUSTOM_MEDIA_AT_RULE.test(atRule.name))
                .flatMap((atRule) => {
                    const parsed = parseCustomMedia(atRule.params);
                    return parsed === false ? [] : [parsed.getName()];
                }),
        );

        const functions = new Map(
            atRules
                .filter((atRule) => FUNCTION_AT_RULE.test(atRule.name))
                .flatMap((atRule) => {
                    const parsed = parseFromTokens(Values.tokenize(atRule.params));
                    return parsed === false
                        ? []
                        : [
                              [
                                  parsed.getName(),
                                  {
                                      name: parsed.getName(),
                                      minArgs: parsed.parameters.filter((param) => param.colon === null).length,
                                      maxArgs: parsed.parameters.length,
                                  },
                              ] as const,
                          ];
                }),
        );

        const hasScrollStateContainer = declarations.some((decl) => CONTAINER_PROP.test(decl.prop) && /scroll-state/iu.test(decl.value) && Values.tokenize(decl.value).some((token) => isTokenIdent(token) && /^scroll-state$/iu.test(token[4].value)));
        const hasShadowScope = rules.some((rule) => SHADOW_HINT.test(rule.selector) && selectorPseudos(rule).some((pseudo) => SHADOW_PSEUDOS.has(pseudo.value.toLowerCase())));

        return {
            declarations,
            rules,
            atRules,
            containers,
            customProperties,
            typedProperties,
            customMedia,
            functions,
            hasScrollStateContainer,
            hasShadowScope,
            rulesByCanonicalSelector: () => byCanonicalCache.getOrInsertComputed(sheet, () => new Map(Record.toEntries(Array.groupBy(rules, canonicalSelector)))),
        };
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Sheet = {
    index,
    resolve: (root: Root, referenceRoots: readonly Root[]) => {
        const indices = [index(root), ...referenceRoots.map(index)];
        return {
            hasCustomProperty: (name: string): boolean => indices.some((entry) => entry.customProperties.has(name)),
            hasCustomMedia: (name: string): boolean => indices.some((entry) => entry.customMedia.has(name)),
            getTypedProperty: (name: string): Option.Option<TypedProperty> => Array.findFirst(indices, (entry) => Option.fromNullishOr(entry.typedProperties.get(name))),
            getFunction: (name: string): Option.Option<CustomFunctionSignature> => Array.findFirst(indices, (entry) => Option.fromNullishOr(entry.functions.get(name))),
            hasScrollStateContainer: indices.some((entry) => entry.hasScrollStateContainer),
        };
    },
    ancestors,
    ruleDeclarations,
    isLayerAtRule,
    atRuleLayerNames,
    layerOf,
    isWithinLayer: (node: Node, topLayers: ReadonlySet<string>): boolean =>
        Option.exists(layerOf(node), (layer) => {
            const [first] = layer.segments();
            return first !== undefined && topLayers.has(first.toLowerCase());
        }),
    propertyName,
    functionScope: (node: Node): ReadonlySet<string> =>
        new Set(
            ancestors(node)
                .filter((ancestor): ancestor is AtRule => ancestor instanceof AtRule && FUNCTION_AT_RULE.test(ancestor.name))
                .flatMap((atRule) => {
                    const parsed = parseFromTokens(Values.tokenize(atRule.params));
                    const params = parsed === false ? [] : parsed.parameters.map((param) => param.getName());
                    const locals = ruleDeclarations(atRule)
                        .filter((decl) => decl.prop.startsWith('--'))
                        .map((decl) => decl.prop);
                    return [...params, ...locals];
                }),
        ),
    parseSelector,
    selectorNodes: (ast: selectorParser.Root): readonly selectorParser.Node[] => flattenSelectorNodes(ast.nodes),
    selectorPseudos,
    resolvedSelector,
    canonicalSelector,
    replaceSelectorNode: (ast: selectorParser.Root, target: selectorParser.Node, replacement: string): string => serializeSelectorNode(ast, target, replacement).replaceAll(/\s+/gu, ' ').trim(),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Sheet };
