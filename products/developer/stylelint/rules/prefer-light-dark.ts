import { Array, Option } from 'effect';
import type { Declaration } from 'postcss';
import type { PostcssResult } from 'stylelint';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEME_FEATURE = 'prefers-color-scheme';
const LIGHT_PROP = /^(?<stem>--.+)-light$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColor = (result: PostcssResult, decl: Declaration): boolean => {
    const nodes = Value.significant(Value.of(decl));
    return (nodes.length === 1 && nodes.every((node) => Option.isSome(Value.color(node)) || Value.isCall('var')(node))) || Value.matches(result, 'color', Value.of(decl));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferLightDark = LintRule.make({
    name: 'prefer-light-dark',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/color_value/light-dark',
    messages: {
        scheme: '"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies',
        pair: (stem: string) => `"${stem}-light" and "${stem}-dark" are a light and a dark copy; one "${stem}: light-dark(<light>, <dark>)" declaration replaces both`,
    },
    options: {},
    compile: (options) => options,
    check: ({ result, sheet }) => [
        ...sheet
            .mediaFeatures()
            .filter(({ feature }) => feature.getName().toLowerCase() === SCHEME_FEATURE)
            .map(({ node, feature }) => ({ node, message: 'scheme' as const, args: [] as const, span: Value.at(node, Value.span(feature)) })),
        ...sheet.containers.flatMap((container) => {
            const props = new Map(Sheet.declarations(container).map((decl) => [decl.prop, decl] as const));
            return [...props].flatMap(([prop, light]) =>
                Array.fromNullishOr(LIGHT_PROP.exec(prop)?.groups?.['stem']).flatMap((stem) =>
                    Array.fromNullishOr(props.get(`${stem}-dark`))
                        .filter((dark) => isColor(result, light) && isColor(result, dark))
                        .map(() => ({ node: light, message: 'pair' as const, args: [stem] as const })),
                ),
            );
        }),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferLightDark };
