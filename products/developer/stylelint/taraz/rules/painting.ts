import { type ColorData, colorDataFitsDisplayP3_Gamut, colorDataFitsRGB_Gamut, serializeRGB } from '@csstools/css-color-parser';
import { type ComponentValue, isFunctionNode, isSimpleBlockNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent, isTokenNumber, isTokenPercentage } from '@csstools/css-tokenizer';
import { isMediaCondition, isMediaConditionListWithAnd, isMediaConditionListWithOr, isMediaFeature, isMediaInParens, isMediaQueryWithoutType, isMediaQueryWithType, type MediaQuery, MediaQueryModifier, modifierFromToken } from '@csstools/media-query-list-parser';
import type { DSNode, Lexer } from 'css-tree';
import { Array, Function, Match, Number } from 'effect';
import type { Declaration } from 'postcss';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] --------------------------------------------------------------------------

const BACKDROP_ROOTS = ['backdrop-filter', 'clip-path', 'filter', 'mask', 'mask-border', 'mask-image', 'mix-blend-mode'];
const ADAPTIVE = ['color', 'image'];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NO_NESTED_BACKDROP_FILTER]

const isActive = (decl: Declaration): boolean => !Value.of(decl).parts.every(Value.isIdent('auto', 'none', 'normal', ...Value.wide));

const isBackdropRoot = (decl: Declaration): boolean => {
    const property = Nodes.property(decl);
    const { nodes } = Value.of(decl);
    const isTranslucent = property === 'opacity' && nodes.some((node) => (Value.token(node, isTokenNumber)?.[4].value ?? 1) < 1 || (Value.token(node, isTokenPercentage)?.[4].value ?? 100) < 100);
    const isAnnounced = property === 'will-change' && nodes.some(Value.isIdent('opacity', ...BACKDROP_ROOTS));
    const isFading = (property === 'transition' || property === 'transition-property') && nodes.some(Value.isIdent('opacity'));
    return isTranslucent || isAnnounced || isFading || (BACKDROP_ROOTS.includes(property) && isActive(decl));
};

// --- [NO_OUT_OF_GAMUT_COLORS]

const fitsRgb = (color: ColorData): boolean => colorDataFitsRGB_Gamut(color) || Value.text([serializeRGB(color, false)]) === Value.text([serializeRGB(color, true)]);

const GAMUTS = [
    { name: 'srgb', fits: fitsRgb },
    { name: 'p3', fits: (color: ColorData) => colorDataFitsDisplayP3_Gamut(color) || fitsRgb(color) },
    { name: 'rec2020', fits: Function.constTrue },
];

const findNarrowestGamut = (queries: readonly MediaQuery[], customMedia: ReadonlyMap<string, readonly MediaQuery[]>, visited: readonly string[] = []): number => {
    const readGamut: (part: unknown) => number = Match.type<unknown>().pipe(
        Match.withReturnType<number>(),
        Match.when(isMediaFeature, (feature) => {
            const name = feature.getName();
            const words = name.toLowerCase() === 'color-gamut' ? feature.tokens().map(([, text]) => text.toLowerCase()) : [];
            const custom = visited.includes(name) ? undefined : customMedia.get(name);
            return custom === undefined
                ? Number.max(
                      0,
                      GAMUTS.findIndex((gamut) => words.includes(gamut.name)),
                  )
                : findNarrowestGamut(custom, customMedia, [...visited, name]);
        }),
        Match.when(isMediaConditionListWithAnd, ({ leading, list }) => Number.ReducerMax.combineAll([leading, ...list.map(({ media }) => media)].map(readGamut))),
        Match.when(isMediaConditionListWithOr, ({ leading, list }) => Number.ReducerMin.combineAll([leading, ...list.map(({ media }) => media)].map(readGamut))),
        Match.when(isMediaQueryWithType, (query) => (query.modifier.some((token) => isTokenIdent(token) && modifierFromToken(token) === MediaQueryModifier.Not) ? 0 : readGamut(query.media))),
        Match.whenOr(isMediaCondition, isMediaInParens, isMediaQueryWithoutType, ({ media }) => readGamut(media)),
        Match.orElse(() => 0),
    );
    return queries.length === 0 ? 0 : Number.ReducerMin.combineAll(queries.map(readGamut));
};

// --- [PREFER_LIGHT_DARK]

const isAdaptiveSyntax: (node: DSNode) => boolean = Match.type<DSNode>().pipe(
    Match.withReturnType<boolean>(),
    Match.discriminators('type')({ Type: ({ name }) => ADAPTIVE.includes(name), Multiplier: ({ term }) => isAdaptiveSyntax(term), Group: ({ terms }) => terms.length === 1 && terms.every((term) => isAdaptiveSyntax(term)) }),
    Match.orElse(Function.constFalse),
);

const fitLightDark = (lexer: Lexer, values: readonly Value['nodes'][]): boolean => ADAPTIVE.some((type) => values.every((nodes) => Value.matches(lexer, type, nodes)));

const isAdaptive = (lexer: Lexer, decl: Declaration, values: readonly Value['nodes'][]): boolean => {
    const literalValues = values.filter((nodes) => nodes.length === 0 || !Value.significant(nodes).every(Value.isCall('var')));
    return fitLightDark(lexer, values) || (Array.fromNullishOr(lexer.getProperty(decl.prop)?.syntax).some((syntax) => isAdaptiveSyntax(syntax)) && fitLightDark(lexer, literalValues));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const painting = [
    defineRule('no-nested-backdrop-filter', {
        messages: { rejected: (property: string) => `This backdrop-filter reads the group its ancestor's "${property}" isolates, not the page. Move one of the two to ::before or ::after` },
        check: ({ sheet, report }) =>
            sheet
                .declared('backdrop-filter')
                .filter(isActive)
                .flatMap((decl) => {
                    const owner = Nodes.owner(decl);
                    const enclosing = owner === undefined ? [] : sheet.related(owner).enclosing.filter((outer) => Selector.of(owner).descendsFrom(Selector.of(outer)) && !Selector.of(outer).has('::before', '::after', ':before', ':after'));
                    const root = enclosing
                        .values()
                        .flatMap(Nodes.declarations)
                        .find((outer) => isBackdropRoot(outer) || sheet.frames(outer).some(isBackdropRoot));
                    return root === undefined ? [] : [report('rejected', decl, root.prop)];
                }),
    }),

    defineRule('no-out-of-gamut-colors', {
        messages: { rejected: (color: string) => `"${color}" lies outside the colors of an sRGB screen, which shows another one. Lower its chroma, or set it under "@media (color-gamut: p3)" beside an sRGB value` },
        check: ({ sheet, sheets, report }) => {
            const customMedia = new Map(sheets.flatMap(Stylesheet.customMedia).map(({ name, queries }) => [name, queries]));
            const findOutOfGamut = (nodes: readonly ComponentValue[], gamut: number): readonly ComponentValue[] =>
                nodes.flatMap((node) => {
                    const color = Value.color(node);
                    const branches = Value.isCall('if')(node) ? Value.branches(node) : [];
                    const inner = isSimpleBlockNode(node) || (isFunctionNode(node) && !Value.isCall('if', 'url')(node)) ? node.value : [];
                    const nested = branches.flatMap(({ condition, value }) => {
                        const [test, ...others] = Value.significant(condition);
                        return findOutOfGamut(value, others.length === 0 && Value.isCall('media')(test) ? Number.max(gamut, findNarrowestGamut(Value.media(test), customMedia)) : gamut);
                    });
                    const isShown = color === false || GAMUTS[gamut]?.fits(color) === true;
                    return isShown ? [...nested, ...(color === false ? findOutOfGamut(inner, gamut) : [])] : [node];
                });
            return sheet.declarations
                .filter(({ value }) => value.includes('('))
                .map((decl) => ({ decl, value: Value.of(decl) }))
                .filter(({ value }) => findOutOfGamut(value.nodes, 0).length > 0)
                .flatMap(({ decl, value }) => {
                    const guards = Nodes.guards(decl).filter(Nodes.isAt('media'));
                    const gamut = Number.max(0, Number.ReducerMax.combineAll(guards.map((guard) => findNarrowestGamut(Value.media(Value.of(guard).nodes), customMedia))));
                    return findOutOfGamut(value.nodes, gamut).map((node) => report('rejected', value.on(node), Value.text([node])));
                });
        },
    }),

    defineRule('prefer-light-dark', {
        messages: { scheme: '"prefers-color-scheme" reads the OS setting. Use "light-dark(<light>, <dark>)" where appearance follows the element’s "color-scheme"', pair: (stem: string) => `Combine "${stem}-light" and "${stem}-dark" through "${stem}: light-dark(<light>, <dark>)"` },
        check: ({ sheet, lexer, report }) => {
            const guardingRules = new Set(sheet.calls('light-dark').map(({ value }) => value.node));
            const schemes = sheet.mediaFeatures
                .filter(({ value: { node }, feature }) => (Nodes.isDeclaration(node) || Nodes.isAt('media')(node)) && feature.getName().toLowerCase() === 'prefers-color-scheme' && !Nodes.guards(node).some((ancestor) => Nodes.isAt('supports')(ancestor) && guardingRules.has(ancestor)))
                .filter(({ value: { node, parts } }) => {
                    const branches = Value.isCall('if')(parts[0]) ? Value.alternatives(parts[0]) : [];
                    return Nodes.isDeclaration(node) ? branches.length > 1 && isAdaptive(lexer, node, branches) : Nodes.nestedDeclarations(node).some((decl) => isAdaptive(lexer, decl, [Value.of(decl).nodes]));
                });
            const pairs = sheet.declarations.flatMap((light) => {
                const stem = /^(?<stem>--.+)-light$/v.exec(Nodes.property(light))?.groups?.['stem'];
                const variants = stem === undefined || light.parent === undefined ? [] : Nodes.declarations(light.parent).filter((decl) => [stem, `${stem}-light`, `${stem}-dark`].includes(Nodes.property(decl)));
                const isPair = variants.length === 2 && variants.some((decl) => Nodes.property(decl) === `${stem}-dark`);
                return stem !== undefined &&
                    isPair &&
                    fitLightDark(
                        lexer,
                        variants.map((decl) => Value.of(decl).nodes),
                    )
                    ? [report('pair', light, stem)]
                    : [];
            });
            return [...schemes.map(({ value, feature }) => report('scheme', value.on(feature))), ...pairs];
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { painting };
