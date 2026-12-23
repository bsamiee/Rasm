import { Array, Effect, Hash, HashSet, Option, Schema } from 'effect';
import { list } from 'postcss';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [VALUES] --------------------------------------------------------------------------

const ORDERED = new Set(['layer', 'property']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireLayer = LintRule.make(import.meta.url, {
    fixable: true,
    messages: {
        unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
        unordered: (layer: string) => `Layer "${layer}" is missing from the @layer order statement. Add the layer to the order or use a declared layer`,
        fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same context. Consolidate into one block`,
    },
    options: { noFragmentedLayers: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) },
    check: ({ root, sheet, registry, options, found }) => {
        const mentions = sheet.at('layer').flatMap((atRule) =>
            Sheet.layerNames(Value.of(atRule))
                .slice(0, atRule.nodes === undefined ? undefined : 1)
                .map((name) => ({ atRule, steps: Sheet.layerSteps(atRule, name), context: Sheet.ancestors(atRule).find((ancestor) => !Sheet.isAt('layer')(ancestor) || ancestor.params.length === 0) ?? root })),
        );
        const missing = mentions.flatMap(({ atRule, steps, context }) =>
            Array.zip(steps, steps.slice(1))
                .filter(([scope, layer]) => HashSet.has(registry.layerScopes, scope.segments) && !HashSet.has(registry.layers, layer.segments))
                .slice(0, 1)
                .map(([, { label }]) => ({ atRule, layer: label, context })),
        );
        const settled = missing.every(({ context }) => context === root) || new Set(missing.map(({ layer }) => layer)).size === 1;
        const blocks = mentions.filter(({ atRule }) => atRule.nodes !== undefined);
        const statements = sheet.layerStatements.filter(({ parent, raws }) => parent === root && raws.params === undefined);
        return [
            ...sheet.rules.filter((rule) => Option.isNone(Selector.owner(rule)) && Sheet.layerOf(rule) === undefined && !Sheet.guards(rule).some(Sheet.isKeyframes)).map((rule) => found('unlayered', rule, rule.selector)),
            ...missing
                .filter(({ atRule }) => atRule.nodes !== undefined && !Sheet.guards(atRule).some((ancestor) => Sheet.isAt('layer')(ancestor) && ancestor.params.length === 0))
                .map(({ atRule, layer }) => {
                    const order = statements.findLast(({ source }) => (source?.start?.offset ?? 0) < (atRule.source?.start?.offset ?? 0));
                    const fix = order &&
                        settled && {
                            node: order,
                            apply: () => {
                                order.assign({ params: Array.dedupe([...list.comma(order.params), layer]).join(', ') });
                            },
                        };
                    return found('unordered', { ...Value.of(atRule).at({ start: 0, end: Value.of(atRule).source.length }), ...(fix && { fix }) }, layer);
                }),
            ...(options.noFragmentedLayers ? [...Map.groupBy(blocks, ({ steps }) => Hash.array(Array.lastNonEmpty(steps).segments)).values()] : []).flatMap((opened) =>
                [...Map.groupBy(opened, ({ context }) => context).values()].flatMap((fragments) => {
                    const [first, ...others] = fragments;
                    const nodes = fragments.flatMap(({ atRule }) => atRule.nodes ?? []);
                    const selectors = nodes.flatMap((node) => (node.type === 'rule' ? [Selector.of(node).canonical] : []));
                    const start = first === undefined ? 0 : opened.indexOf(first);
                    const joins = new Set(selectors).size === selectors.length && fragments.every((fragment, index) => opened[start + index] === fragment) && !others.some(({ atRule }) => Sheet.descendants(atRule).some((node) => node.type === 'atrule' && ORDERED.has(node.name.toLowerCase())));
                    return others.map(({ atRule, steps }) => {
                        const fix = {
                            node: root,
                            apply: () => {
                                first?.atRule.append(atRule.nodes ?? []);
                                atRule.remove();
                            },
                        };
                        return found('fragmentedLayer', { node: atRule, ...(joins && { fix }) }, Array.lastNonEmpty(steps).label);
                    });
                }),
            ),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireLayer };
