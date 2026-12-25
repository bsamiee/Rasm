import { Array, Effect, HashSet, Schema } from 'effect';
import { type AnyNode, type AtRule, type Declaration, list } from 'postcss';
import stylelint from 'stylelint';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';
import { groups } from '#/groups';
import { reachable } from '#/reachable';

// --- [VALUES] --------------------------------------------------------------------------

const HOST = new Map<string, ReadonlySet<string>>(stylelint.reference.longhandSubPropertiesOfShorthandProperties);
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
const LONGHANDS = new Map(
    [...HOST.keys(), ...RESETS.keys()].map((shorthand) => {
        const host = reachable((name) => HOST.get(name) ?? [], [shorthand]);
        const all = reachable((name) => [...(HOST.get(name) ?? []), ...(RESETS.get(name) ?? [])], [shorthand]);
        return [shorthand, { all, own: all.difference(host) }] as const;
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NO_OVERRIDDEN_DECLARATIONS]

const nameOf = (atRule: AtRule): string => {
    const { parts } = Value.of(atRule);
    return `@${atRule.name.toLowerCase()} ${Value.canonical(atRule.nodes === undefined ? parts.slice(0, 1) : parts)}`;
};

const isLater = (later: Declaration, decl: Declaration): boolean => Nodes.offset(later) > Nodes.offset(decl) && (later.important === true || decl.important !== true);

const sets = (later: Declaration, decl: Declaration): boolean => {
    const name = Nodes.property(later);
    const property = Nodes.property(decl);
    const isReset = name === 'all' && !Nodes.isCustom(decl) && property !== 'direction' && property !== 'unicode-bidi';
    return isReset || name === property || LONGHANDS.get(name)?.all.has(property) === true;
};

// --- [REQUIRE_LAYER]

const isAnonymous = (node: AnyNode): boolean => Nodes.isAt('layer')(node) && node.params.length === 0;

const statements = (sheet: Stylesheet): readonly AtRule[] => sheet.at('layer').filter((atRule) => atRule.nodes === undefined && Nodes.ancestors(atRule).every((ancestor) => ancestor.type === 'root' || (Nodes.isAt('layer')(ancestor) && !isAnonymous(ancestor))));

const paths = (atRule: AtRule) => {
    const parent = Stylesheet.layerOf(atRule);
    return Stylesheet.layerNames(Value.of(atRule)).map((name) => {
        const steps = name.segments().map((_, index) => name.slice(0, index + 1));
        return [parent, ...steps.map((step) => parent?.concat(step) ?? step)].map((layer) => ({ segments: layer?.segments() ?? [], label: layer?.name() ?? '' }));
    });
};

const pairs = (path: ReturnType<typeof paths>[number]) => Array.zip(path, path.slice(1)).map(([scope, layer]) => ({ scope: scope.segments, layer: layer.segments, label: layer.label }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const cascade = [
    defineRule('no-overridden-declarations', {
        messages: {
            redefined: (definition: string) => `"${definition}" below replaces this one. Remove one of the two`,
            reset: (longhand: string, shorthand: string) => `"${shorthand}" below resets "${longhand}". Move "${longhand}" after it`,
            startingStyle: (property: string, later: string) => `"${later}" below overrides "${property}" in this @starting-style. Move @starting-style after it`,
        },
        options: {},
        check: ({ sheet, found }) => {
            const definitions = groups(sheet.at('counter-style', 'custom-media', 'font-palette-values', 'keyframes', 'position-try', 'property'), ({ parent }) => parent, nameOf).flatMap((named) => named.slice(0, -1));
            const resets = sheet.declared(...LONGHANDS.keys()).flatMap((later) => {
                const longhands = LONGHANDS.get(Nodes.property(later));
                const siblings = later.parent === undefined ? [] : Nodes.declarations(later.parent);
                return siblings.filter((decl) => longhands?.own.has(Nodes.property(decl)) === true && isLater(later, decl)).map((decl) => found('reset', decl, Nodes.property(decl), Nodes.property(later)));
            });
            const starting = sheet
                .at('starting-style')
                .flatMap(Nodes.descendants)
                .filter((node) => node.type === 'decl');
            return [
                ...definitions.map((atRule) => found('redefined', atRule, nameOf(atRule))),
                ...resets,
                ...starting.flatMap((decl) =>
                    Nodes.rules(decl)
                        .slice(0, 1)
                        .flatMap((rule) => sheet.selecting(Selector.of(rule).canonical))
                        .filter((rule) => Nodes.covers(rule, decl) && !Nodes.guards(rule).some(Nodes.isAt('starting-style')))
                        .flatMap(Nodes.declarations)
                        .filter((later) => isLater(later, decl) && sets(later, decl))
                        .slice(0, 1)
                        .map((later) => found('startingStyle', decl, Nodes.property(decl), Nodes.property(later))),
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
        check: ({ sheet, sheets, options, found }) => {
            const { root } = sheet;
            const unlayered = sheet.rules.filter((rule) => Nodes.rules(rule).length === 0 && Stylesheet.layerOf(rule) === undefined && !Nodes.guards(rule).some(Nodes.isKeyframes));
            const mentions = sheet.at('layer').flatMap((atRule) =>
                paths(atRule)
                    .slice(0, atRule.nodes === undefined ? undefined : 1)
                    .map((path) => ({ atRule, path, label: path.at(-1)?.label ?? '', context: Nodes.ancestors(atRule).find((ancestor) => !Nodes.isAt('layer')(ancestor) || isAnonymous(ancestor)) ?? root })),
            );

            const declared = sheets.flatMap(statements).flatMap(paths).flatMap(pairs);
            const scopes = HashSet.fromIterable(declared.map(({ scope }) => scope));
            const layers = HashSet.fromIterable(declared.map(({ layer }) => layer));
            const missing = mentions.flatMap(({ atRule, path, context }) =>
                pairs(path)
                    .filter(({ scope, layer }) => HashSet.has(scopes, scope) && !HashSet.has(layers, layer))
                    .slice(0, 1)
                    .map(({ label }) => ({ atRule, label, context })),
            );
            const isSettled = missing.every(({ context }) => context === root) || new Set(missing.map(({ label }) => label)).size === 1;
            const orders = isSettled ? statements(sheet).filter(({ parent, raws }) => parent === root && raws.params === undefined) : [];
            const unordered = missing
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
                    return found('unordered', { ...Value.of(atRule).at(), fix }, label);
                });

            const blocks = mentions.filter(({ atRule }) => atRule.nodes !== undefined && options.noFragmentedLayers);
            const fragmented = groups(blocks, ({ label }) => label).flatMap((opened) =>
                groups(opened, ({ context }) => context).flatMap((fragments) => {
                    const [{ atRule: first, label }, ...others] = fragments;
                    const start = opened.indexOf(fragments[0]);
                    const rules = fragments.flatMap(({ atRule }) => (atRule.nodes ?? []).flatMap((node) => (node.type === 'rule' ? [Selector.of(node).canonical] : [])));
                    const isRun = fragments.every((fragment, index) => opened[start + index] === fragment);
                    const canJoin = isRun && new Set(rules).size === rules.length && !others.some(({ atRule }) => Nodes.descendants(atRule).some(Nodes.isAt('layer', 'property')));
                    return others.map(({ atRule }) => {
                        const fix = {
                            node: root,
                            apply: () => {
                                first.append(atRule.nodes ?? []);
                                atRule.remove();
                            },
                        };
                        return found('fragmentedLayer', { node: atRule, fix: canJoin ? fix : undefined }, label);
                    });
                }),
            );
            return [...unlayered.map((rule) => found('unlayered', rule, rule.selector)), ...unordered, ...fragmented];
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { cascade };
