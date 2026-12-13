import { color } from '@csstools/css-color-parser';
import { isFunctionNode, isWhiteSpaceOrCommentNode } from '@csstools/css-parser-algorithms';
import { Array, Option, Record, Schema } from 'effect';
import type { Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Values } from '#/ast/values';
import { defineRule } from '#/define';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCHEME_FEATURE = 'prefers-color-scheme';
const PAIR_PROP = /^(?<stem>--.+)-(?:light|dark)$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isColorValue = (decl: Declaration, lexer: ReturnType<typeof Values.lexer>): boolean => {
    const [only, ...rest] = Values.parseDecl(decl).filter((item) => !isWhiteSpaceOrCommentNode(item));
    return (rest.length === 0 && only !== undefined && (color(only) !== false || (isFunctionNode(only) && only.getName().toLowerCase() === 'var'))) || Option.exists(lexer, (entry) => entry.matchType('color', decl.value.trim()).error === null);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferLightDark = defineRule({
    name: 'rasm/prefer-light-dark',
    messages: {
        scheme: '"prefers-color-scheme" reads the OS setting, not the "color-scheme" the theme sets; one "light-dark(<light>, <dark>)" declaration replaces the light and dark copies',
        pair: (stem: string) => `"${stem}-light" and "${stem}-dark" are a light and a dark copy; one "${stem}: light-dark(<light>, <dark>)" declaration replaces both`,
    },
    meta: { url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/color_value/light-dark' },
    primary: Schema.Literal(true),
    secondary: {},
    prepare: () => ({}),
    check: ({ root, result }) => {
        const sheet = Sheet.index(root);
        const lexer = Values.lexer(result);
        const schemes = sheet
            .mediaFeatures()
            .filter(({ feature }) => feature.getName().toLowerCase() === SCHEME_FEATURE)
            .map(({ node, offset, feature }) => {
                const { start, end } = Values.span(feature);
                return { node, message: 'scheme' as const, args: [] as const, span: { start: offset + start, end: offset + end } };
            });
        const pairs = sheet.containers.flatMap((container) =>
            Record.toEntries(
                Array.groupBy(
                    Sheet.ruleDeclarations(container).flatMap((decl) => Array.fromNullishOr(PAIR_PROP.exec(decl.prop)?.groups?.['stem']).map((stem) => ({ stem, decl }))),
                    ({ stem }) => stem,
                ),
            ).flatMap(([stem, entries]) =>
                Option.all({ light: Array.findLast(entries, ({ decl }) => decl.prop === `${stem}-light`), dark: Array.findLast(entries, ({ decl }) => decl.prop === `${stem}-dark`) }).pipe(
                    Option.filter(({ light, dark }) => isColorValue(light.decl, lexer) && isColorValue(dark.decl, lexer)),
                    Option.map(({ light }) => ({ node: light.decl, message: 'pair' as const, args: [stem] as const })),
                    Option.toArray,
                ),
            ),
        );
        return [...schemes, ...pairs];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferLightDark };
