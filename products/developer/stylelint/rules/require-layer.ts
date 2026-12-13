import { Array, Effect, Option, pipe, Record, Schema } from 'effect';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireLayer = LintRule.make({
    name: 'require-layer',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/@layer',
    messages: {
        unlayered: (selector: string) => `Expected rule "${selector}" to be nested inside a named @layer`,
        unordered: (layer: string) => `Layer "${layer}" is missing from the @layer order statement, so it lands last and outranks every declared layer; name a declared layer`,
        fragmentedLayer: (layer: string) => `Unexpected duplicate @layer "${layer}" block in the same stylesheet; consolidate into one block`,
    },
    options: { noFragmentedLayers: Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(true))) },
    compile: (options) => options,
    check: ({ sheet, resolved, options }) =>
        pipe(
            sheet.atRules.flatMap((atRule) => (Sheet.at('layer')(atRule) && atRule.nodes !== undefined ? Array.fromNullishOr(Sheet.layerNames(atRule)[0]).map((name) => ({ atRule, steps: Sheet.layerSteps(atRule, name) })) : [])),
            (blocks) => [
                ...sheet.rules.filter((rule) => Option.isNone(Sheet.owner(rule)) && Option.isNone(Sheet.layerOf(rule)) && !Sheet.ancestors(rule).some(Sheet.isKeyframes)).map((rule) => ({ node: rule, message: 'unlayered' as const, args: [rule.selector] as const })),
                ...blocks.flatMap(({ atRule, steps }) => Option.toArray(resolved.unorderedLayer(steps)).map((layer) => ({ node: atRule, message: 'unordered' as const, args: [layer] as const, span: Value.at(atRule, { start: 0, end: atRule.params.length }) }))),
                ...(options.noFragmentedLayers ? Record.values(Array.groupBy(blocks, ({ steps }) => Array.lastNonEmpty(steps))).flatMap((group) => group.slice(1).map(({ atRule, steps }) => ({ node: atRule, message: 'fragmentedLayer' as const, args: [Array.lastNonEmpty(steps)] as const }))) : []),
            ],
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireLayer };
