import type { DSNode, Lexer } from 'css-tree';
import { type ColorData, colorDataFitsDisplayP3_Gamut, colorDataFitsRGB_Gamut, serializeRGB } from '@csstools/css-color-parser';
import { type ComponentValue, isFunctionNode, isSimpleBlockNode, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenNumber, isTokenPercentage } from '@csstools/css-tokenizer';
import { Array, Option } from 'effect';
import type { Declaration } from 'postcss';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] ------------------------------------------------------------------------

const BACKDROP_ROOTS = ['backdrop-filter', 'clip-path', 'filter', 'mask', 'mask-border', 'mask-image', 'mix-blend-mode'];
const ADAPTIVE = ['color', 'image'];

// --- [OPERATIONS] --------------------------------------------------------------------

// --- [NO_NESTED_BACKDROP_FILTER]

const isActive = (decl: Declaration): boolean => !Value.of(decl).parts.every(Value.isIdent('auto', 'none', 'normal', ...Value.wide));

const isBackdropRoot = (decl: Declaration): boolean => {
    const property = Nodes.property(decl);
    const { nodes } = Value.of(decl);
    const isTranslucent = property === 'opacity' && nodes.some((node) => isTokenNode(node) && ((isTokenNumber(node.value) && node.value[4].value < 1) || (isTokenPercentage(node.value) && node.value[4].value < 100)));
    const isAnnounced = property === 'will-change' && nodes.some(Value.isIdent('opacity', ...BACKDROP_ROOTS));
    const isFading = (property === 'transition' || property === 'transition-property') && nodes.some(Value.isIdent('opacity'));
    return isTranslucent || isAnnounced || isFading || (BACKDROP_ROOTS.includes(property) && isActive(decl));
};

// --- [NO_OUT_OF_GAMUT_COLORS]

const fitsRgb = (color: ColorData): boolean => colorDataFitsRGB_Gamut(color) || serializeRGB(color, false).toString() === serializeRGB(color, true).toString();

const colors = (nodes: readonly ComponentValue[]) =>
    nodes.flatMap((node): readonly { readonly node: ComponentValue; readonly fits: readonly boolean[] }[] =>
        Value.color(node).pipe(
            Option.match({
                onSome: (color) => [{ node, fits: [fitsRgb(color), colorDataFitsDisplayP3_Gamut(color)] }],
                onNone: () => ((isFunctionNode(node) && !Value.isCall('url')(node)) || isSimpleBlockNode(node) ? colors(node.value) : []),
            }),
        ),
    );

const gamut = (decl: Declaration): number =>
    Nodes.guards(decl)
        .filter(Nodes.isAt('media'))
        .flatMap((media) => Value.media(Value.of(media).nodes))
        .filter((feature) => feature.getName().toLowerCase() === 'color-gamut')
        .flatMap((feature) => feature.tokens())
        .reduce((widest, [, text]) => Math.max(widest, ['srgb', 'p3', 'rec2020'].indexOf(text.toLowerCase())), 0);

// --- [PREFER_LIGHT_DARK]

const isAdaptiveSyntax = (node: DSNode | null | undefined): boolean => (node?.type === 'Type' && ADAPTIVE.includes(node.name)) || (node?.type === 'Multiplier' && isAdaptiveSyntax(node.term)) || (node?.type === 'Group' && node.terms.length === 1 && node.terms.every(isAdaptiveSyntax));

const fitLightDark = (lexer: Lexer, values: readonly Value['nodes'][]): boolean => ADAPTIVE.some((type) => values.every((nodes) => Value.matches(lexer, type, nodes)));

const isAdaptive = (lexer: Lexer, decl: Declaration, values: readonly Value['nodes'][]): boolean => {
    const written = values.filter((nodes) => !nodes.some(Value.isCall('var')) || !Value.significant(nodes).every(Value.isCall('var')));
    return fitLightDark(lexer, values) || (isAdaptiveSyntax(lexer.getProperty(decl.prop)?.syntax) && fitLightDark(lexer, written));
};

// --- [COMPOSITION] -------------------------------------------------------------------

const painting = [
    defineRule('no-nested-backdrop-filter', {
        messages: { rejected: (property: string) => `This backdrop-filter reads the group its ancestor's "${property}" isolates, not the page. Move one of the two to ::before or ::after` },
        options: {},
        check: ({ sheet, found }) => {
            const animated = (decl: Declaration): readonly Declaration[] =>
                ['animation', 'animation-name'].includes(Nodes.property(decl))
                    ? sheet.keyframes
                          .filter(({ params }) => Value.of(decl).idents.has(params.trim().toLowerCase()))
                          .flatMap(Nodes.descendants)
                          .filter((node) => node.type === 'decl')
                    : [];
            return sheet
                .declared('backdrop-filter')
                .filter(isActive)
                .flatMap((decl) => {
                    const isolating = Array.fromOption(Nodes.owner(decl))
                        .flatMap((owner) => sheet.related(owner).enclosing.filter((outer) => Selector.of(owner).descendsFrom(Selector.of(outer)) && !Selector.of(outer).has('::before', '::after', ':before', ':after')))
                        .flatMap(Nodes.declarations)
                        .find((outer) => [outer, ...animated(outer)].some(isBackdropRoot));
                    return isolating === undefined ? [] : [found('rejected', decl, isolating.prop)];
                });
        },
    }),

    defineRule('no-out-of-gamut-colors', {
        messages: { rejected: (color: string) => `"${color}" lies outside the colors of an sRGB screen, which shows another one. Lower its chroma, or set it under "@media (color-gamut: p3)" beside an sRGB value` },
        options: {},
        check: ({ sheet, found }) =>
            sheet.properties
                .flatMap(([, declarations]) => declarations)
                .filter(({ value }) => value.includes('('))
                .flatMap((decl) => {
                    const value = Value.of(decl);
                    const outside = colors(value.nodes).filter(({ fits }) => fits.includes(false));
                    const reach = outside.length === 0 ? 0 : gamut(decl);
                    return outside.filter(({ fits }) => fits[reach] === false).map(({ node }) => found('rejected', value.on(node), node.toString()));
                }),
    }),

    defineRule('prefer-light-dark', {
        messages: { scheme: '"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme"', pair: (stem: string) => `Combine "${stem}-light" and "${stem}-dark" through "${stem}: light-dark(<light>, <dark>)"` },
        options: {},
        check: ({ sheet, lexer, found }) => {
            const supported = new Set(sheet.calls('light-dark').map(({ value }) => value.node));
            const schemes = sheet.mediaFeatures
                .filter(({ value: { node }, feature }) => (node.type === 'decl' || Nodes.isAt('media')(node)) && feature.getName().toLowerCase() === 'prefers-color-scheme' && !Nodes.guards(node).some((ancestor) => Nodes.isAt('supports')(ancestor) && supported.has(ancestor)))
                .filter(({ value: { node, parts } }) => {
                    const [first] = parts;
                    const branches = Value.isCall('if')(first) ? Value.branches(first).map(({ value }) => value) : [];
                    return node.type === 'decl' ? branches.length > 1 && isAdaptive(lexer, node, branches) : Nodes.descendants(node).some((decl) => decl.type === 'decl' && isAdaptive(lexer, decl, [Value.of(decl).nodes]));
                });
            const pairs = sheet.customProperties.flatMap((light) => {
                const stem = /^(?<stem>--.+)-light$/v.exec(Nodes.property(light))?.groups?.['stem'];
                const peers = Map.groupBy(stem === undefined || light.parent === undefined ? [] : Nodes.declarations(light.parent), Nodes.property);
                const [dark, ...darks] = peers.get(`${stem}-dark`) ?? [];
                const isPair = dark !== undefined && darks.length === 0 && peers.get(`${stem}-light`)?.length === 1 && !peers.has(stem ?? '');
                return stem !== undefined && isPair && fitLightDark(lexer, [Value.of(light).nodes, Value.of(dark).nodes]) ? [found('pair', light, stem)] : [];
            });
            return [...schemes.map(({ value, feature }) => found('scheme', value.on(feature))), ...pairs];
        },
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { painting };
