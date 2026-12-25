import { Array, Effect, HashSet, Schema } from 'effect';
import { type AnyNode, type AtRule, type Declaration, list } from 'postcss';
import stylelint from 'stylelint';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] --------------------------------------------------------------------------

const HOST = new Map<string, ReadonlySet<string>>(stylelint.reference.longhandSubPropertiesOfShorthandProperties);
const ALL_EXEMPT = new Set(['direction', 'unicode-bidi']);
const RESETS = new Map<string, readonly string[]>([
    ['animation', ['animation-range', 'animation-timeline', 'animation-trigger']],
    ['animation-range', ['animation-range-start', 'animation-range-end']],
    ['background-position', ['background-position-x', 'background-position-y']],
    ['columns', ['column-height', 'column-wrap']],
    ['container', ['container-name', 'container-type']],
    ['corner', ['corner-top', 'corner-bottom']],
    ['corner-shape', ['corner-top-shape', 'corner-bottom-shape']],
    ['grid-gap', ['column-gap', 'row-gap']],
    ['interest-delay', ['interest-delay-start', 'interest-delay-end']],
    ['marker', ['marker-start', 'marker-mid', 'marker-end']],
    ['offset', ['offset-anchor', 'offset-distance', 'offset-path', 'offset-position', 'offset-rotate']],
    ['position-try', ['position-try-fallbacks', 'position-try-order']],
    ['row-rule', ['row-rule-color', 'row-rule-style', 'row-rule-width']],
    ['rule', ['column-rule', 'row-rule']],
    ['scroll-timeline', ['scroll-timeline-axis', 'scroll-timeline-name']],
    ['text-box', ['text-box-edge', 'text-box-trim']],
    ['text-wrap', ['text-wrap-mode', 'text-wrap-style']],
    ['timeline-trigger', ['timeline-trigger-activation-range', 'timeline-trigger-active-range', 'timeline-trigger-name', 'timeline-trigger-source']],
    ['transition', ['transition-behavior']],
    ['view-timeline', ['view-timeline-axis', 'view-timeline-inset', 'view-timeline-name']],
    ['white-space', ['text-wrap-mode', 'white-space-collapse']],
    ...['block', 'inline'].flatMap((axis) => ['color', 'style', 'width'].map((part) => [`border-${axis}-${part}`, [`border-${axis}-start-${part}`, `border-${axis}-end-${part}`]] as const)),
    ...['bottom-left', 'bottom-right', 'end-end', 'end-start', 'start-end', 'start-start', 'top-left', 'top-right'].map((corner) => [`corner-${corner}`, [`border-${corner}-radius`, `corner-${corner}-shape`]] as const),
    ...Object.entries({
        'block-end': ['end-start', 'end-end'],
        'block-start': ['start-start', 'start-end'],
        bottom: ['bottom-left', 'bottom-right'],
        'inline-end': ['start-end', 'end-end'],
        'inline-start': ['start-start', 'end-start'],
        left: ['top-left', 'bottom-left'],
        right: ['top-right', 'bottom-right'],
        top: ['top-left', 'top-right'],
    }).flatMap(([side, corners]) => ['', '-shape'].map((part) => [`corner-${side}${part}`, corners.map((corner) => `corner-${corner}${part}`)] as const)),
    ...['activation', 'active'].map((phase) => [`timeline-trigger-${phase}-range`, [`timeline-trigger-${phase}-range-start`, `timeline-trigger-${phase}-range-end`]] as const),
    ...['break', 'color', 'inset', 'inset-cap', 'inset-end', 'inset-junction', 'inset-start', 'style', 'visibility-items', 'width'].map((part) => [`rule-${part}`, [`column-rule-${part}`, `row-rule-${part}`]] as const),
    ...['column-rule-inset', 'row-rule-inset'].flatMap((inset) => [
        [inset, [`${inset}-cap`, `${inset}-junction`]] as const,
        ...['cap', 'junction'].map((place) => [`${inset}-${place}`, [`${inset}-${place}-start`, `${inset}-${place}-end`]] as const),
        ...['end', 'start'].map((side) => [`${inset}-${side}`, [`${inset}-cap-${side}`, `${inset}-junction-${side}`]] as const),
    ]),
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NO_OVERRIDDEN_DECLARATIONS]

const expand = (shorthand: string, tables: readonly ReadonlyMap<string, Iterable<string>>[]): readonly string[] => tables.flatMap((table) => [...(table.get(shorthand) ?? [])]).flatMap((longhand) => [longhand, ...expand(longhand, tables)]);

const LONGHANDS = new Map(
    [...HOST.keys(), ...RESETS.keys()].map((shorthand) => {
        const all = new Set(expand(shorthand, [HOST, RESETS]));
        return [shorthand, { all, own: all.difference(new Set(expand(shorthand, [HOST]))) }] as const;
    }),
);

const readName = (atRule: AtRule): string => {
    const { parts } = Value.of(atRule);
    return `@${atRule.name.toLowerCase()} ${Value.canonical(atRule.nodes === undefined ? parts.slice(0, 1) : parts)}`;
};

const isLater = (later: Declaration, decl: Declaration): boolean => Nodes.offset(later) > Nodes.offset(decl) && (later.important === true || decl.important !== true);

const isOverriding = (later: Declaration, decl: Declaration): boolean => {
    const name = Nodes.property(later);
    const property = Nodes.property(decl);
    const isReset = name === 'all' && !Nodes.isCustom(decl) && !ALL_EXEMPT.has(property);
    return isReset || name === property || LONGHANDS.get(name)?.all.has(property) === true;
};

// --- [REQUIRE_LAYER]

const isAnonymous = (node: AnyNode): boolean => Nodes.isAt('layer')(node) && node.params.length === 0;

const findOrderStatements = (sheet: Stylesheet): readonly AtRule[] => sheet.at('layer').filter((atRule) => atRule.nodes === undefined && Nodes.ancestors(atRule).every((ancestor) => Nodes.isRoot(ancestor) || (Nodes.isAt('layer')(ancestor) && !isAnonymous(ancestor))));

const readLayerPaths = (atRule: AtRule) => {
    const parent = Stylesheet.layerOf(atRule);
    return Stylesheet.layerNames(Value.of(atRule)).map((name) => {
        const steps = name.segments().map((_, index) => name.slice(0, index + 1));
        return [parent, ...steps.map((step) => parent?.concat(step) ?? step)].map((layer) => ({ segments: layer?.segments() ?? [], label: layer?.name() ?? '' }));
    });
};

const pairScopes = (path: ReturnType<typeof readLayerPaths>[number]) => Array.zip(path, path.slice(1)).map(([scope, layer]) => ({ scope: scope.segments, layer: layer.segments, label: layer.label }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const cascade = [
    defineRule('no-overridden-declarations', {
        messages: {
            redefined: (definition: string) => `"${definition}" below replaces this one. Remove one of the two`,
            reset: (longhand: string, shorthand: string) => `"${shorthand}" below resets "${longhand}". Move "${longhand}" after it`,
            startingStyle: (property: string, later: string) => `"${later}" below overrides "${property}" in this @starting-style. Move @starting-style after it`,
        },
        options: {},
        check: ({ sheet, report }) => {
            const definitions = Map.groupBy(sheet.at('counter-style', 'custom-media', 'font-palette-values', 'keyframes', 'position-try', 'property'), ({ parent }) => parent)
                .values()
                .flatMap((siblings) => Map.groupBy(siblings, readName).values())
                .flatMap((repeats) => repeats.slice(0, -1));
            const resets = sheet.declared(...LONGHANDS.keys()).flatMap((later) => {
                const longhands = LONGHANDS.get(Nodes.property(later));
                const siblings = later.parent === undefined ? [] : Nodes.declarations(later.parent);
                return siblings.filter((decl) => longhands?.own.has(Nodes.property(decl)) === true && isLater(later, decl)).map((decl) => report('reset', decl, Nodes.property(decl), Nodes.property(later)));
            });
            const startingDeclarations = sheet.at('starting-style').flatMap(Nodes.nestedDeclarations);
            return [
                ...definitions.map((atRule) => report('redefined', atRule, readName(atRule))),
                ...resets,
                ...startingDeclarations.flatMap((decl) =>
                    Nodes.rules(decl)
                        .slice(0, 1)
                        .flatMap((rule) => sheet.selecting(Selector.of(rule).canonical))
                        .filter((rule) => Nodes.covers(rule, decl) && !Nodes.guards(rule).some(Nodes.isAt('starting-style')))
                        .flatMap(Nodes.declarations)
                        .filter((later) => isLater(later, decl) && isOverriding(later, decl))
                        .slice(0, 1)
                        .map((later) => report('startingStyle', decl, Nodes.property(decl), Nodes.property(later))),
                ),
            ];
        },
    }),

    defineRule('require-layer', {
        fixable: true,
        messages: {
            unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
            unordered: (layer: string) => `Layer "${layer}" is missing from the @layer order statement. Add the layer to the order or use a declared layer`,
            fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same context. Consolidate into one block`,
        },
        options: { noFragmentedLayers: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) },
        check: ({ sheet, sheets, options, report }) => {
            const { root } = sheet;
            const unlayered = sheet.rules.filter((rule) => Nodes.rules(rule).length === 0 && Stylesheet.layerOf(rule) === undefined && !Nodes.guards(rule).some(Nodes.isKeyframes));
            const layerRules = sheet.at('layer').flatMap((atRule) =>
                readLayerPaths(atRule)
                    .slice(0, atRule.nodes === undefined ? undefined : 1)
                    .map((path) => ({ atRule, path, label: path.at(-1)?.label ?? '', context: Nodes.ancestors(atRule).find((ancestor) => !Nodes.isAt('layer')(ancestor) || isAnonymous(ancestor)) ?? root })),
            );

            const declaredPairs = sheets.flatMap(findOrderStatements).flatMap(readLayerPaths).flatMap(pairScopes);
            const scopes = HashSet.fromIterable(declaredPairs.map(({ scope }) => scope));
            const layers = HashSet.fromIterable(declaredPairs.map(({ layer }) => layer));
            const missingLayers = layerRules.flatMap(({ atRule, path, context }) =>
                pairScopes(path)
                    .filter(({ scope, layer }) => HashSet.has(scopes, scope) && !HashSet.has(layers, layer))
                    .slice(0, 1)
                    .map(({ label }) => ({ atRule, label, context })),
            );
            const isSettled = missingLayers.every(({ context }) => context === root) || new Set(missingLayers.map(({ label }) => label)).size === 1;
            const orders = isSettled ? findOrderStatements(sheet).filter(({ parent, raws }) => parent === root && raws.params === undefined) : [];
            const unordered = missingLayers
                .filter(({ atRule }) => atRule.nodes !== undefined && !Nodes.guards(atRule).some(isAnonymous))
                .map(({ atRule, label }) => {
                    const [fix] = orders
                        .filter((order) => Nodes.offset(order) < Nodes.offset(atRule))
                        .slice(-1)
                        .map((node) => ({
                            node,
                            apply: () => {
                                node.assign({ params: Array.dedupe([...list.comma(node.params), label]).join(', ') });
                            },
                        }));
                    return report('unordered', { ...Value.of(atRule).at(), fix }, label);
                });

            const blocks = layerRules.filter(({ atRule }) => atRule.nodes !== undefined && options.noFragmentedLayers);
            const fragmented = Map.groupBy(blocks, ({ label }) => label)
                .values()
                .flatMap((sameLayerBlocks) =>
                    Map.groupBy(sameLayerBlocks, ({ context }) => context)
                        .values()
                        .map((fragments) => ({ sameLayerBlocks, fragments })),
                )
                .flatMap(({ sameLayerBlocks, fragments }) => {
                    const others = fragments.slice(1);
                    const [start = 0] = fragments.slice(0, 1).map((fragment) => sameLayerBlocks.indexOf(fragment));
                    const rules = fragments.flatMap(({ atRule }) => (atRule.nodes ?? []).filter(Nodes.isRule).map((rule) => Selector.of(rule).canonical));
                    const isRun = fragments.every((fragment, index) => sameLayerBlocks[start + index] === fragment);
                    const canJoin = isRun && new Set(rules).size === rules.length && !others.some(({ atRule }) => Nodes.descendants(atRule).some(Nodes.isAt('layer', 'property')));
                    return Array.cartesian(fragments.slice(0, 1), others).map(([{ atRule: first, label }, { atRule }]) => {
                        const fix = {
                            node: root,
                            apply: () => {
                                first.append(atRule.nodes ?? []);
                                atRule.remove();
                            },
                        };
                        return report('fragmentedLayer', { node: atRule, fix: canJoin ? fix : undefined }, label);
                    });
                });
            return [...unlayered.map((rule) => report('unlayered', rule, rule.selector)), ...unordered, ...fragmented];
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { cascade };
