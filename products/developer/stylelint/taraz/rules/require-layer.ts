import { Array, Effect, Hash, Option, Schema } from 'effect';
import { list } from 'postcss';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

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
        const blocks = sheet
            .at('layer')
            .filter(({ nodes }) => nodes !== undefined)
            .flatMap((atRule) =>
                Sheet.layerNames(Value.of(atRule))
                    .slice(0, 1)
                    .map((name) => ({ atRule, steps: Sheet.layerSteps(atRule, name), context: Sheet.ancestors(atRule).find((ancestor) => !Sheet.isAt('layer')(ancestor) || ancestor.params.length === 0) ?? root })),
            );
        const statements = sheet.layerStatements.filter(({ parent, raws }) => parent === root && raws.params === undefined);
        return [
            ...sheet.rules.filter((rule) => Option.isNone(Selector.owner(rule)) && Sheet.layerOf(rule) === undefined && !Sheet.guards(rule).some(Sheet.isKeyframes)).map((rule) => found('unlayered', rule, rule.selector)),
            ...blocks
                .filter(({ atRule }) => !Sheet.guards(atRule).some((ancestor) => Sheet.isAt('layer')(ancestor) && ancestor.params.length === 0))
                .flatMap(({ atRule, steps }) =>
                    Array.fromOption(registry.unorderedLayer(steps)).map((layer) => {
                        const order = statements.findLast(({ source }) => (source?.start?.offset ?? 0) < (atRule.source?.start?.offset ?? 0));
                        const apply = (): void => {
                            order?.assign({ params: Array.dedupe([...list.comma(order.params), layer]).join(', ') });
                        };
                        return found('unordered', { ...Value.of(atRule).at({ start: 0, end: Value.of(atRule).source.length }), ...(order !== undefined && { fix: { node: order, apply } }) }, layer);
                    }),
                ),
            ...(options.noFragmentedLayers ? [...Map.groupBy(blocks, ({ context }) => context).values()] : [])
                .flatMap((context) => [...Map.groupBy(context, ({ steps }) => Hash.array(Array.lastNonEmpty(steps).segments)).values()])
                .flatMap((fragments) => {
                    const [first, ...others] = fragments;
                    const selectors = fragments.flatMap(({ atRule }) => (atRule.nodes ?? []).flatMap((node) => (node.type === 'rule' ? [Selector.of(node).canonical] : [])));
                    const distinct = new Set(selectors).size === selectors.length;
                    return others.map(({ atRule, steps }) =>
                        found(
                            'fragmentedLayer',
                            {
                                node: atRule,
                                ...(distinct &&
                                    atRule.nodes?.every((node) => node.type !== 'atrule' || !ORDERED.has(node.name.toLowerCase())) === true && {
                                        fix: {
                                            node: root,
                                            apply: () => {
                                                first?.atRule.append(atRule.nodes ?? []);
                                                atRule.remove();
                                            },
                                        },
                                    }),
                            },
                            Array.lastNonEmpty(steps).label,
                        ),
                    );
                }),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireLayer };
