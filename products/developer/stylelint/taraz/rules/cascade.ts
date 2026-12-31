import { parseFromTokens } from '@csstools/cascade-layer-name-parser';
import { Effect, Formatter, Schema } from 'effect';
import type { AtRule, Declaration } from 'postcss';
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
    const [first] = parts;
    const name = Nodes.isAt('function', 'mixin')(atRule) ? Value.callee(first) : undefined;
    const key = atRule.nodes === undefined || parts.length === 1 ? Value.nameOf(first) : undefined;
    return `@${Nodes.atRuleName(atRule)} ${name ?? key ?? Value.canonical(parts)}`;
};

const isLater = (later: Declaration, decl: Declaration): boolean => Nodes.offset(later) > Nodes.offset(decl) && (later.important === true || decl.important !== true);

const isOverriding = (later: Declaration, decl: Declaration): boolean => {
    const name = Nodes.property(later);
    const property = Nodes.property(decl);
    const isReset = name === 'all' && !Nodes.isCustom(decl) && !ALL_EXEMPT.has(property);
    return isReset || name === property || LONGHANDS.get(name)?.all.has(property) === true;
};

// --- [REQUIRE_LAYER]

const layerNames = (node: AtRule) => {
    const value = Value.of(node);
    const [, layer, ...conditions] = value.parts;
    const imported = Value.isCall('layer')(layer) && conditions.length === 0 && layer.value.length > 0;
    const named = imported ? parseFromTokens(Value.tokens(layer.value)) : [];
    return Nodes.isAt('layer')(node) ? Stylesheet.layerNames(value) : named;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const cascade = [
    defineRule('no-overridden-declarations', {
        messages: {
            redefined: (definition: string) => `"${definition}" below replaces this one. Remove one of the two`,
            reset: (longhand: string, shorthand: string) => `"${shorthand}" below resets "${longhand}". Move "${longhand}" after it`,
            startingStyle: (property: string, later: string) => `"${later}" below overrides "${property}" in this @starting-style. Move @starting-style after it`,
        },
        check: ({ sheet, report }) => {
            const definitions = Stylesheet.groups(sheet.at('counter-style', 'custom-media', 'font-palette-values', 'function', 'keyframes', 'mixin', 'position-try', 'property'), ({ parent }) => parent, readName).flatMap((repeats) => repeats.slice(0, -1));
            const resets = sheet.declared(...LONGHANDS.keys()).flatMap((later) => {
                const longhands = LONGHANDS.get(Nodes.property(later));
                const siblings = later.parent === undefined ? [] : Nodes.declarations(later.parent);
                return siblings.filter((decl) => longhands?.own.has(Nodes.property(decl)) === true && isLater(later, decl)).map((decl) => report('reset', decl, Nodes.property(decl), Nodes.property(later)));
            });
            const startingDeclarations = sheet.at('starting-style').flatMap(Nodes.nestedDeclarations);
            return [
                ...definitions.map((atRule) => report('redefined', atRule, readName(atRule))),
                ...resets,
                ...startingDeclarations.flatMap((decl) => {
                    const owner = Nodes.owner(decl);
                    const peers = owner === undefined ? [] : sheet.selecting(Selector.of(owner).canonical);
                    const later = peers
                        .values()
                        .filter((rule) => Nodes.covers(rule, decl) && !Nodes.guards(rule).some(Nodes.isAt('starting-style')))
                        .flatMap(Nodes.declarations)
                        .find((entry) => isLater(entry, decl) && isOverriding(entry, decl));
                    return later === undefined ? [] : [report('startingStyle', decl, Nodes.property(decl), Nodes.property(later))];
                }),
            ];
        },
    }),

    defineRule('require-layer', {
        fixable: true,
        messages: {
            unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
            redundantOrder: 'Layer order is already established. Remove this @layer statement',
            fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same context. Consolidate into one block`,
        },
        options: { noFragmentedLayers: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) },
        check: ({ sheet, options, report }) => {
            const unlayered = sheet.rules.filter((rule) => Nodes.owner(rule) === undefined && Stylesheet.layerOf(rule) === undefined && !Nodes.guards(rule).some(Nodes.isKeyframes));
            const entries = sheet.nodes.filter(Nodes.isAt('import', 'layer')).map((node) => ({ node, names: layerNames(node) }));
            const paths = entries.flatMap(({ node, names }) => {
                const context = Nodes.ancestors(node).find((parent) => !Nodes.isAt('layer')(parent) || Stylesheet.layerNames(Value.of(parent)).length === 0);
                const prefix = Stylesheet.layerOf(node)?.segments() ?? [];
                return names.flatMap((name) => {
                    const parts = name.segments();
                    return parts.map((_, index) => ({ node, context, path: Formatter.formatJson([...prefix, ...parts.slice(0, index + 1)]) }));
                });
            });
            const introductions = new Set(
                Stylesheet.groups(
                    paths,
                    ({ context }) => context,
                    ({ path }) => path,
                ).map(([first]) => first.node),
            );
            const redundant = entries.filter(({ node, names }) => Nodes.isAt('layer')(node) && node.nodes === undefined && names.length > 0 && !introductions.has(node));
            const fragmented = (options.noFragmentedLayers ? entries : []).toReversed().flatMap(({ node, names: [name] }) => {
                const prior = node.prev();
                const adjacent = prior !== undefined && Nodes.isAt('layer')(prior) && prior.nodes !== undefined && node.nodes !== undefined;
                const [previous] = adjacent ? Stylesheet.layerNames(Value.of(prior)) : [];
                return adjacent && name !== undefined && previous !== undefined && name.equal(previous) ? [{ node, name, prior }] : [];
            });
            return [
                ...unlayered.map((rule) => report('unlayered', rule, rule.selector)),
                ...redundant.map(({ node }) => report('redundantOrder', node)),
                ...fragmented.map(({ node, name, prior }) => {
                    const fix = {
                        node: sheet.root,
                        apply: () => {
                            prior.append(node.nodes ?? []);
                            node.remove();
                        },
                    };
                    const annotated = [node.raws.afterName, Value.of(node).text, node.raws.between].some((text) => text?.includes('/*'));
                    return report('fragmentedLayer', { node, fix: annotated ? undefined : fix }, name.name());
                }),
            ];
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { cascade };
