import { type ColorData, colorDataFitsDisplayP3_Gamut, colorDataFitsRGB_Gamut, serializeRGB } from '@csstools/css-color-parser';
import { type ComponentValue, isFunctionNode, isSimpleBlockNode } from '@csstools/css-parser-algorithms';
import { isTokenIdent, isTokenNumber, isTokenPercentage } from '@csstools/css-tokenizer';
import { isMediaCondition, isMediaConditionListWithAnd, isMediaConditionListWithOr, isMediaFeature, isMediaInParens, isMediaQueryWithoutType, isMediaQueryWithType, type MediaQuery, MediaQueryModifier, modifierFromToken } from '@csstools/media-query-list-parser';
import type { Lexer } from 'css-tree';
import { Function, Match, Number } from 'effect';
import type { Declaration } from 'postcss';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] --------------------------------------------------------------------------

const MASKS = ['mask', 'mask-border', 'mask-border-source', 'mask-image'];
const BACKDROP_ROOTS = ['backdrop-filter', 'clip-path', 'filter', 'mix-blend-mode'];

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NO_NESTED_BACKDROP_FILTER]

const isActive = (decl: Declaration): boolean => {
    const { parts } = Value.of(decl);
    return !parts.some(Value.isSubstitution) && !parts.every(Value.isIdent('auto', 'none', 'normal', ...Value.wide));
};

const isBackdropRoot = (decl: Declaration, lexer: Lexer): boolean => {
    const property = Nodes.property(decl);
    const { nodes } = Value.of(decl);
    const isTranslucent = property === 'opacity' && Value.simplify(nodes, { rawPercentages: true }).some((node) => (Value.token(node, isTokenNumber)?.[4].value ?? 1) < 1 || (Value.token(node, isTokenPercentage)?.[4].value ?? 100) < 100);
    const isAnnounced = property === 'will-change' && nodes.some(Value.isIdent('opacity', ...BACKDROP_ROOTS, ...MASKS));
    const isMasked = MASKS.includes(property) && Value.of(decl).parts.some((part) => Value.matches(lexer, 'image', [part]));
    return isTranslucent || isAnnounced || isMasked || (BACKDROP_ROOTS.includes(property) && isActive(decl));
};

const isEffective = (decl: Declaration): boolean => {
    const property = Nodes.property(decl);
    const group = property === 'mask' || property === 'mask-image' ? ['mask', 'mask-image'] : [property];
    return decl.parent !== undefined && Nodes.winner(Nodes.declarations(decl.parent), ...group) === decl;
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
            const words =
                name.toLowerCase() === 'color-gamut'
                    ? feature
                          .tokens()
                          .filter(isTokenIdent)
                          .map((token) => token[4].value.toLowerCase())
                    : [];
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const painting = [
    defineRule('no-nested-backdrop-filter', {
        messages: { rejected: (property: string) => `This backdrop-filter reads the group its ancestor's "${property}" isolates. Move the isolating effect to ::before or ::after to blur the page` },
        check: ({ sheet, lexer, report }) =>
            sheet
                .declared('backdrop-filter')
                .filter((decl) => isActive(decl) && isEffective(decl))
                .flatMap((decl) => {
                    const owner = Nodes.owner(decl);
                    const enclosing =
                        owner === undefined
                            ? []
                            : sheet.related(owner).enclosing.filter((outer) => {
                                  const ancestor = Selector.of(outer);
                                  return Nodes.covers(outer, decl) && Selector.of(owner).descendsFrom(ancestor) && !Selector.holds(ancestor.canonical, ':root') && !ancestor.has('::before', '::after', ':before', ':after');
                              });
                    const root = enclosing
                        .values()
                        .flatMap(Nodes.declarations)
                        .find((outer) => (isBackdropRoot(outer, lexer) || sheet.frames(outer).some((frame) => isBackdropRoot(frame, lexer))) && isEffective(outer));
                    return root === undefined ? [] : [report('rejected', decl, root.prop)];
                }),
    }),

    defineRule('no-out-of-gamut-colors', {
        messages: { rejected: (color: string, gamut: string) => `"${color}" lies outside ${gamut}. Lower its chroma or restrict it to a wider color-gamut with a fallback` },
        check: ({ sheet, sheets, report }) => {
            const customMedia = new Map(sheets.flatMap(Stylesheet.customMedia).map(({ name, queries }) => [name, queries]));
            const branchGamut = (condition: readonly ComponentValue[]): number => {
                const parts = Value.significant(condition);
                const gamuts = parts
                    .filter((part) => !Value.isIdent('and', 'or')(part))
                    .map((part) => {
                        const nested = isSimpleBlockNode(part) ? branchGamut(part.value) : 0;
                        return Value.isCall('media')(part) ? findNarrowestGamut(Value.media(part), customMedia) : nested;
                    });
                const reducer = parts.some(Value.isIdent('or')) ? Number.ReducerMin : Number.ReducerMax;
                return parts.some(Value.isIdent('not')) ? 0 : Number.max(0, reducer.combineAll(gamuts));
            };
            const mediaGamut = Function.memoize((guard: Value) => findNarrowestGamut(Value.media(guard.nodes), customMedia));
            return sheet.declarations
                .filter(({ value }) => value.includes('('))
                .flatMap((decl) => {
                    const value = Value.of(decl);
                    const guards = Nodes.guards(decl).filter(Nodes.isAt('media')).map(Value.of).map(mediaGamut);
                    const colors = (nodes: readonly ComponentValue[], gamut: number): readonly ReturnType<typeof report>[] =>
                        nodes.flatMap((node) => {
                            const color = Value.color(node);
                            const isRelative = isFunctionNode(node) && Value.isIdent('from')(Value.significant(node.value)[0]);
                            const inner = isSimpleBlockNode(node) || (isFunctionNode(node) && !isRelative && !Value.isCall('url', 'color-mix')(node)) ? node.value : [];
                            const nested = (): ReturnType<typeof colors> => (Value.isCall('if')(node) ? Value.branches(node).flatMap((branch) => colors(branch.value, Number.max(gamut, branchGamut(branch.condition)))) : colors(inner, gamut));
                            const outside = color !== false && GAMUTS[gamut]?.fits(color) !== true ? [report('rejected', value.on(node), Value.text([node]), gamut === 0 ? 'sRGB' : 'Display P3')] : [];
                            return color === false ? nested() : outside;
                        });
                    return colors(value.nodes, Number.max(0, Number.ReducerMax.combineAll(guards)));
                });
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { painting };
