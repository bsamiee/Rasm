import type { ComponentValue } from '@csstools/css-parser-algorithms';
import type { DSNode, Lexer } from 'css-tree';
import { Array, Option } from 'effect';
import type { Declaration } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIGHT_PROP = /^(?<stem>--.+)-light$/u;
const ADAPTIVE = ['color', 'image'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const alternatives = (lexer: Lexer, values: readonly (readonly ComponentValue[])[]): boolean => ADAPTIVE.some((type) => values.every((nodes) => Value.matches(lexer, type, nodes)));

const propertyType = (node: DSNode | null | undefined): string | undefined => {
    const inner = node?.type === 'Multiplier' ? node.term : node?.type === 'Group' && node.terms.length === 1 ? node.terms[0] : undefined;
    return node?.type === 'Type' ? node.name : inner && propertyType(inner);
};

const isReference = (nodes: readonly ComponentValue[]): boolean => nodes.length > 0 && nodes.every(Value.isCall('var'));

const adaptive = (lexer: Lexer, decl: Declaration, values: readonly (readonly ComponentValue[])[]): boolean => {
    const type = propertyType(lexer.getProperty(decl.prop)?.syntax) ?? '';
    return alternatives(lexer, values) || (ADAPTIVE.includes(type) && values.every((nodes) => Value.matches(lexer, type, nodes) || isReference(Value.significant(nodes))));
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
        const isSwitched = (value: Value): boolean => {
            const { node } = value;
            const branches = Value.significant(value.nodes).slice(0, 1).filter(Value.isCall('if')).flatMap(Value.branches);
            return node.type === 'decl'
                ? branches.length > 1 &&
                      adaptive(
                          lexer,
                          node,
                          branches.map((branch) => branch.value),
                      )
                : Sheet.descendants(node).some((decl) => decl.type === 'decl' && adaptive(lexer, decl, [Value.of(decl).nodes]));
        };
        return [
            ...features.filter(({ value }) => isSwitched(value)).map(({ value, feature }) => found('scheme', value.at(Value.span(feature)))),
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
