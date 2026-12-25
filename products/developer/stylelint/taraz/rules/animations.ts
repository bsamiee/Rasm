import { type ComponentValue, isTokenNode } from '@csstools/css-parser-algorithms';
import { isTokenDimension } from '@csstools/css-tokenizer';
import { Array, Option } from 'effect';
import type { Rule } from 'postcss';
import { Nodes } from '#/ast/nodes';
import { Selector } from '#/ast/selector';
import { Stylesheet } from '#/ast/stylesheet';
import { Value } from '#/ast/value';
import { defineRule } from '#/define-rule';

// --- [VALUES] --------------------------------------------------------------------------

const GEOMETRY = /^(?:c[xy]|[dxy]|r[xy]?)$/v;
const LAYOUT = [
    GEOMETRY,
    /^(?:contain-intrinsic-|max-|min-)?(?:block-size|height|inline-size|width)$/v,
    /^(?:bottom|inset(?:-(?:block|inline)(?:-(?:end|start))?)?|left|right|top)$/v,
    /^(?:margin|padding)(?:-(?:bottom|left|right|top)|-(?:block|inline)(?:-(?:end|start))?)?$/v,
    /^border(?:-(?:bottom|left|right|top)|-(?:block|inline)(?:-(?:end|start))?)?-width$/v,
    /^(?:(?:(?:grid-)?(?:column|row)-|grid-)?gap|column-(?:height|width)|columns|flex(?:-(?:basis|grow|shrink))?|grid-template-(?:columns|rows))$/v,
    /^(?:baseline-shift|font(?:-(?:size(?:-adjust)?|stretch|style|variation-settings|weight|width))?|letter-spacing|line-height|tab-size|text-(?:indent|shadow|size-adjust)|vertical-align|word-spacing)$/v,
    /^(?:aspect-ratio|border-spacing|contain-intrinsic-size|list-style-image|object-view-box|shape-margin|stroke-(?:miterlimit|width)|zoom)$/v,
];
const TRANSFORMS = /^(?:offset(?:-.+)?|perspective(?:-origin)?|rotate|scale|transform(?:-origin)?|translate)$/v;
const MARKS = new Set(['circle', 'ellipse', 'foreignobject', 'g', 'image', 'line', 'path', 'polygon', 'polyline', 'rect', 'text', 'textpath', 'tspan', 'use']);
const TIMINGS = new Set(['allow-discrete', 'ease', 'ease-in', 'ease-in-out', 'ease-out', 'linear', 'normal', 'step-end', 'step-start']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMark = (sheet: Stylesheet, rule: Rule): boolean => Selector.of(rule).subjects?.isSubsetOf(MARKS) === true || sheet.related(rule).element.some((entry) => Nodes.declarations(entry).some((decl) => GEOMETRY.test(Nodes.property(decl))));

const items = (nodes: readonly ComponentValue[]): readonly (readonly ComponentValue[])[] =>
    Value.split(nodes, 'comma')
        .map(Value.significant)
        .flatMap(([first, ...rest]) => (rest.length === 0 && Value.isCall('if')(first) ? Value.branches(first).flatMap(({ value }) => items(value)) : [[...Array.fromNullishOr(first), ...rest]]));

const animated = (parts: readonly ComponentValue[]) => {
    const named = parts.find((part) => Option.exists(Value.ident(part), (name) => !TIMINGS.has(name)));
    const time = parts.find((part) => isTokenNode(part) && isTokenDimension(part.value));
    const isInstant = isTokenNode(time) && isTokenDimension(time.value) && time.value[4].value === 0;
    const isOpen = named === undefined && parts.some((part) => Value.isCall('attr', 'env', 'if', 'var')(part) || Value.isCustomCall(part));
    return isInstant || isOpen ? [] : Array.fromNullishOr(named ?? parts[0]).map((part) => ({ part, property: Option.getOrElse(Value.ident(named), () => 'all') }));
};

// --- [COMPOSITION] -------------------------------------------------------------------

const animations = [
    defineRule('no-discrete-starting-style', {
        messages: { rejected: (property: string) => `The transition of "${property}" lacks allow-discrete, so the element shows or hides at once and this @starting-style never plays` },
        options: {},
        check: ({ sheet, found }) =>
            sheet.at('starting-style').flatMap((atRule) => {
                const targets = Option.match(Nodes.owner(atRule), { onSome: Array.of, onNone: () => (atRule.nodes ?? []).filter((child) => child.type === 'rule') });
                const declarations = [...new Set(targets.flatMap((rule) => sheet.related(rule).element))].flatMap(Nodes.declarations);
                const discrete = Stylesheet.transitions(declarations)
                    .flatMap(({ tokens, isDiscrete }) => (isDiscrete ? [] : Array.getSomes(tokens.map(Value.ident))))
                    .find((name) => name === 'display' || name === 'overlay' || name === 'content-visibility');
                return discrete === undefined ? [] : [found('rejected', atRule, discrete)];
            }),
    }),

    defineRule('no-layout-animation', {
        messages: {
            box: (property: string) => `Animating "${property}" lays the page out again in every frame. Animate translate, scale, opacity or clip-path`,
            mark: (property: string) => `Animating "${property}" of a shape lays its <svg> out again in every frame. Animate its opacity, colors, clip-path or stroke-dashoffset, or move the whole <svg>`,
            every: 'This transition animates every property that changes, layout included. Name the properties it animates',
        },
        options: {},
        check: ({ sheet, found }) => {
            const transitions = sheet
                .declared('transition', 'transition-property')
                .filter(({ parent }) => parent !== undefined)
                .filter((decl) => Nodes.winner(Nodes.declarations(decl.parent ?? sheet.root), 'transition', 'transition-property') === decl)
                .flatMap((decl) => {
                    const isShape = Option.exists(Nodes.owner(decl), (rule) => isMark(sheet, rule));
                    return items(Value.of(decl).nodes)
                        .flatMap(animated)
                        .map(({ part, property }) => ({ site: Value.of(decl).on(part), property, isShape }));
                });
            const shapes = new Set(sheet.rules.flatMap((rule) => (isMark(sheet, rule) ? Nodes.declarations(rule).flatMap((decl) => sheet.frames(decl)) : [])));
            const frames = sheet.keyframes.flatMap(Nodes.descendants).flatMap((node) => (node.type === 'decl' ? [{ site: node, property: Nodes.property(node), isShape: shapes.has(node) }] : []));
            return [...transitions, ...frames].flatMap(({ site, property, isShape }) => {
                const isLayout = LAYOUT.some((pattern) => pattern.test(property)) || (isShape && TRANSFORMS.test(property));
                const isShapeOnly = isShape || GEOMETRY.test(property);
                return [...(property === 'all' ? [found('every', site)] : []), ...(isLayout ? [found(isShapeOnly ? 'mark' : 'box', site, property)] : [])];
            });
        },
    }),
];

// --- [EXPORTS] -----------------------------------------------------------------------

export { animations };
