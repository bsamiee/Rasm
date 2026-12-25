import { Array, Effect, HashSet, Option, Schema } from 'effect';
import { type AnyNode, type AtRule, type Declaration, list } from 'postcss';
import stylelint from 'stylelint';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] ------------------------------------------------------------------------

const LONGHANDS = new Map<string, ReadonlySet<string>>(stylelint.reference.longhandSubPropertiesOfShorthandProperties);
const RESETS = new Map<string, readonly string[]>([
    ['animation', ['animation-timeline', 'animation-range', 'animation-range-start', 'animation-range-end']],
    ['animation-range', ['animation-range-start', 'animation-range-end']],
    ['columns', ['column-height', 'column-wrap']],
    ['container', ['container-name', 'container-type']],
    ['offset', ['offset-anchor', 'offset-distance', 'offset-path', 'offset-position', 'offset-rotate']],
    ['position-try', ['position-try-fallbacks', 'position-try-order']],
    ['scroll-timeline', ['scroll-timeline-axis', 'scroll-timeline-name']],
    ['text-box', ['text-box-edge', 'text-box-trim']],
    ['text-wrap', ['text-wrap-mode', 'text-wrap-style']],
    ['transition', ['transition-behavior']],
    ['view-timeline', ['view-timeline-axis', 'view-timeline-inset', 'view-timeline-name']],
    ['white-space', ['text-wrap-mode', 'white-space-collapse']],
]);

// --- [OPERATIONS] --------------------------------------------------------------------

const nameOf = (atRule: AtRule): string => {
    const { parts } = Value.of(atRule);
    return `@${atRule.name.toLowerCase()} ${Value.canonical(atRule.nodes === undefined ? parts.slice(0, 1) : parts)}`;
};

const sets = (later: Declaration, decl: Declaration): boolean => {
    const property = Nodes.property(decl);
    const name = Nodes.property(later);
    const isReset = name === 'all' && !Nodes.isCustom(decl) && property !== 'direction' && property !== 'unicode-bidi';
    return isReset || name === property || LONGHANDS.get(name)?.has(property) === true || RESETS.get(name)?.includes(property) === true;
};

const isLater = (later: Declaration, decl: Declaration): boolean => Nodes.offset(later) > Nodes.offset(decl) && (later.important === true || decl.important !== true);

// --- [COMPOSITION] -------------------------------------------------------------------

const cascade = [
    defineRule('no-overridden-declarations', {
        messages: {
            redefined: (definition: string) => `"${definition}" below replaces this one. Remove one of the two`,
            reset: (longhand: string, shorthand: string) => `"${shorthand}" below resets "${longhand}". Move "${longhand}" after it`,
            startingStyle: (property: string, later: string) => `"${later}" below overrides "${property}" in this @starting-style. Move @starting-style after it`,
        },
        options: {},
        check: ({ sheet, found }) => [
            ...[...Map.groupBy(sheet.at('counter-style', 'custom-media', 'font-palette-values', 'keyframes', 'position-try', 'property'), ({ parent }) => parent).values()]
                .flatMap((siblings) => [...Map.groupBy(siblings, nameOf)])
                .flatMap(([name, definitions]) => definitions.slice(0, -1).map((atRule) => found('redefined', atRule, name))),
            ...[...RESETS].flatMap(([shorthand, longhands]) =>
                sheet.declared(shorthand).flatMap((later) =>
                    sheet
                        .declared(...longhands)
                        .filter((decl) => decl.parent === later.parent && isLater(later, decl))
                        .map((decl) => found('reset', decl, Nodes.property(decl), shorthand)),
                ),
            ),
            ...sheet
                .at('starting-style')
                .flatMap(Nodes.descendants)
                .filter((node) => node.type === 'decl')
                .flatMap((decl) =>
                    Array.fromOption(Nodes.owner(decl))
                        .flatMap((rule) => sheet.selecting(Selector.of(rule).canonical))
                        .filter((rule) => Nodes.covers(rule, decl) && !Nodes.guards(rule).some(Nodes.isAt('starting-style')))
                        .flatMap(Nodes.declarations)
                        .filter((later) => isLater(later, decl) && sets(later, decl))
                        .slice(0, 1)
                        .map((later) => found('startingStyle', decl, Nodes.property(decl), Nodes.property(later))),
                ),
        ],
    }),

    defineRule('require-layer', {
        fixable: true,
        messages: {
            unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
            unordered: (layer: string) => `Layer "${layer}" is missing from the @layer order statement. Add the layer to the order or use a declared layer`,
            fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same context. Consolidate into one block`,
        },
        options: { noFragmentedLayers: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) },
        check: ({ sheet, registry, options, found }) => {
            const { root } = sheet;
            const isAnonymous = (node: AnyNode): boolean => Nodes.isAt('layer')(node) && node.params.length === 0;
            const mentions = sheet.at('layer').flatMap((atRule) =>
                Stylesheet.layerNames(Value.of(atRule))
                    .slice(0, atRule.nodes === undefined ? undefined : 1)
                    .map((name) => ({ atRule, steps: Stylesheet.layerSteps(atRule, name), context: Nodes.ancestors(atRule).find((ancestor) => !Nodes.isAt('layer')(ancestor) || isAnonymous(ancestor)) ?? root })),
            );
            const unlayered = sheet.rules.filter((rule) => Option.isNone(Nodes.owner(rule)) && Stylesheet.layerOf(rule) === undefined && !Nodes.guards(rule).some(Nodes.isKeyframes));

            const missing = mentions.flatMap(({ atRule, steps, context }) =>
                Array.zip(steps, steps.slice(1))
                    .filter(([scope, layer]) => HashSet.has(registry.layerScopes, scope.segments) && !HashSet.has(registry.layers, layer.segments))
                    .slice(0, 1)
                    .map(([, { label }]) => ({ atRule, layer: label, context })),
            );
            const isSettled = missing.every(({ context }) => context === root) || new Set(missing.map(({ layer }) => layer)).size === 1;
            const statements = sheet.layerStatements.filter(({ parent, raws }) => isSettled && parent === root && raws.params === undefined);
            const unordered = missing
                .filter(({ atRule }) => atRule.nodes !== undefined && !Nodes.guards(atRule).some(isAnonymous))
                .map(({ atRule, layer }) => {
                    const fixes = Array.fromNullishOr(statements.findLast((statement) => Nodes.offset(statement) < Nodes.offset(atRule))).map((node) => ({
                        node,
                        apply: () => {
                            node.assign({ params: Array.dedupe([...list.comma(node.params), layer]).join(', ') });
                        },
                    }));
                    return found('unordered', { ...Value.of(atRule).at(), ...(fixes[0] && { fix: fixes[0] }) }, layer);
                });

            const blocks = mentions.filter(({ atRule }) => atRule.nodes !== undefined && options.noFragmentedLayers);
            const fragmented = [...Map.groupBy(blocks, ({ steps }) => Array.lastNonEmpty(steps).label)].flatMap(([label, opened]) =>
                [...Map.groupBy(opened, ({ context }) => context).values()].flatMap((fragments) => {
                    const [first, ...others] = fragments.map(({ atRule }) => atRule);
                    const start = opened.findIndex(({ atRule }) => atRule === first);
                    const selectors = fragments.flatMap(({ atRule }) => (atRule.nodes ?? []).flatMap((node) => (node.type === 'rule' ? [Selector.of(node).canonical] : [])));
                    const canJoin = new Set(selectors).size === selectors.length && fragments.every((fragment, index) => opened[start + index] === fragment) && !others.some((atRule) => Nodes.descendants(atRule).some(Nodes.isAt('layer', 'property')));
                    return others.map((atRule) => {
                        const fix = {
                            node: root,
                            apply: () => {
                                first?.append(atRule.nodes ?? []);
                                atRule.remove();
                            },
                        };
                        return found('fragmentedLayer', { node: atRule, ...(canJoin && { fix }) }, label);
                    });
                }),
            );
            return [...unlayered.map((rule) => found('unlayered', rule, rule.selector)), ...unordered, ...fragmented];
        },
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { cascade };
