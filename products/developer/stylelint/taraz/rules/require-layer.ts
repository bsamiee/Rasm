import { Array, Effect, HashSet, Option, pipe, Schema } from 'effect';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireLayer = LintRule.make(import.meta.url, {
    messages: {
        unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
        unordered: (layer: string) => `Layer "${layer}" is missing from the @layer order statement. Add the layer to the order or use a declared layer`,
        fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same context. Consolidate into one block`,
    },
    options: { noFragmentedLayers: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) },
    check: ({ root, sheet, resolved, options }) =>
        pipe(
            sheet.atRules
                .filter((atRule) => Sheet.at('layer')(atRule) && atRule.nodes !== undefined)
                .flatMap((atRule) =>
                    Array.fromNullishOr(Sheet.layerNames(atRule)[0]).map((name) => ({
                        atRule,
                        ancestors: Sheet.ancestors(atRule),
                        steps: Sheet.layerSteps(atRule, name),
                    })),
                ),
            (blocks) => [
                ...sheet.rules.filter((rule) => Option.isNone(Selector.owner(rule)) && Option.isNone(Sheet.layerOf(rule)) && !Sheet.ancestors(rule).some(Sheet.isKeyframes)).map((rule) => ({ node: rule, message: 'unlayered' as const, args: [rule.selector] as const })),
                ...blocks.flatMap(({ atRule, ancestors, steps }) =>
                    ancestors.some((ancestor) => Sheet.at('layer')(ancestor) && ancestor.params.length === 0)
                        ? []
                        : Option.toArray(resolved.unorderedLayer(steps)).map((layer) => ({ node: atRule, message: 'unordered' as const, args: [layer] as const, span: Value.of(atRule).at({ start: 0, end: atRule.params.length }) })),
                ),
                ...(options.noFragmentedLayers
                    ? Map.groupBy(blocks, ({ ancestors }) => ancestors.find((ancestor) => !Sheet.at('layer')(ancestor) || ancestor.params.length === 0) ?? root)
                          .values()
                          .flatMap((context) =>
                              Array.mapAccum(context, HashSet.empty<readonly string[]>(), (seen, { atRule, steps }) => {
                                  const { label, segments } = Array.lastNonEmpty(steps);
                                  return HashSet.has(seen, segments) ? [seen, [{ node: atRule, message: 'fragmentedLayer' as const, args: [label] as const }]] : [HashSet.add(seen, segments), []];
                              })[1].flat(),
                          )
                    : []),
            ],
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireLayer };
