import type { ComponentValue } from '@csstools/css-parser-algorithms';
import type { DSNode, Lexer } from 'css-tree';
import type { Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIGHT_PROP = /^(?<stem>--.+)-light$/u;
const ADAPTIVE = ['color', 'image'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (lexer: Lexer, values: readonly (readonly ComponentValue[])[]): boolean => ADAPTIVE.some((type) => values.every((nodes) => Value.matches(lexer, type, nodes)));

const isAdaptive = (node: DSNode | null | undefined): boolean => (node?.type === 'Type' && ADAPTIVE.includes(node.name)) || (node?.type === 'Multiplier' && isAdaptive(node.term)) || (node?.type === 'Group' && node.terms.length === 1 && node.terms.every(isAdaptive));

const adaptive = (lexer: Lexer, decl: Declaration, values: readonly (readonly ComponentValue[])[]): boolean => {
    const literal = values.filter((nodes) => !nodes.some(Value.isCall('var')) || !Value.significant(nodes).every(Value.isCall('var')));
    return alternatives(lexer, values) || (isAdaptive(lexer.getProperty(decl.prop)?.syntax) && alternatives(lexer, literal));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferLightDark = LintRule.make(import.meta.url, {
    messages: {
        scheme: '"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme"',
        pair: (stem: string) => `Combine "${stem}-light" and "${stem}-dark" through "${stem}: light-dark(<light>, <dark>)"`,
    },
    options: {},
    check: ({ sheet, lexer, found }) => {
        const supported = new Set(sheet.calls('light-dark').map(({ value }) => value.node));
        const features = sheet.mediaFeatures.filter(({ value: { node }, feature }) => (node.type === 'decl' || Sheet.isAt('media')(node)) && feature.getName().toLowerCase() === 'prefers-color-scheme' && !Sheet.guards(node).some((ancestor) => Sheet.isAt('supports')(ancestor) && supported.has(ancestor)));
        return [
            ...features.flatMap(({ value, feature }) => {
                const { node, nodes } = value;
                const branches = Value.significant(nodes)
                    .slice(0, 1)
                    .filter(Value.isCall('if'))
                    .flatMap(Value.branches)
                    .map((branch) => branch.value);
                const switched = node.type === 'decl' ? branches.length > 1 && adaptive(lexer, node, branches) : Sheet.descendants(node).some((decl) => decl.type === 'decl' && adaptive(lexer, decl, [Value.of(decl).nodes]));
                return switched ? [found('scheme', value.at(Value.span(feature)))] : [];
            }),
            ...sheet.customProperties.flatMap((light) => {
                const stem = LIGHT_PROP.exec(Sheet.property(light))?.groups?.['stem'];
                const peers = stem === undefined || light.parent === undefined ? [] : Sheet.declarations(light.parent);
                const [own, dark, combined] = ['-light', '-dark', ''].map((suffix) => peers.filter((decl) => Sheet.property(decl) === `${stem ?? ''}${suffix}`));
                return stem !== undefined &&
                    own?.length === 1 &&
                    dark?.length === 1 &&
                    combined?.length === 0 &&
                    alternatives(
                        lexer,
                        [light, ...dark].map((decl) => Value.of(decl).nodes),
                    )
                    ? [found('pair', light, stem)]
                    : [];
            }),
        ];
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferLightDark };
