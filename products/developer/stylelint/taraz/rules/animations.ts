import type { ComponentValue } from '@csstools/css-parser-algorithms';
import { isTokenDimension } from '@csstools/css-tokenizer';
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

const animated = (parts: readonly ComponentValue[]) => {
    const named = parts.find((part) => Value.ident(part) !== undefined && !TIMINGS.has(Value.ident(part) ?? ''));
    const [duration] = parts.flatMap((part) => Value.token(part, isTokenDimension)?.[4].value ?? []);
    const isOpen = named === undefined && parts.some((part) => Value.isCall('attr', 'env', 'if', 'var')(part) || Value.isCustomCall(part));
    return duration === 0 || isOpen ? [] : [named ?? parts[0]].flatMap((part) => (part === undefined ? [] : [{ part, property: Value.ident(named) ?? 'all' }]));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const animations = [
    defineRule('no-discrete-starting-style', {
        messages: { rejected: (property: string) => `The transition of "${property}" lacks allow-discrete, so the element shows or hides at once and this @starting-style never plays` },
        options: {},
        check: ({ sheet, found }) =>
            sheet.at('starting-style').flatMap((atRule) => {
                const [owner] = Nodes.rules(atRule);
                const targets = owner === undefined ? (atRule.nodes ?? []).filter((child) => child.type === 'rule') : [owner];
                const element = new Set(targets.flatMap((rule) => sheet.related(rule).element));
                return Stylesheet.transitions([...element].flatMap(Nodes.declarations))
                    .flatMap(({ tokens, isDiscrete }) => (isDiscrete ? [] : tokens.flatMap((token) => Value.ident(token) ?? [])))
                    .filter((name) => name === 'display' || name === 'overlay' || name === 'content-visibility')
                    .slice(0, 1)
                    .map((name) => found('rejected', atRule, name));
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
            const transitions = sheet.transitions.flatMap(({ value, tokens }) => {
                const [owner] = Nodes.rules(value.node);
                return animated(tokens).map(({ part, property }) => ({ site: value.on(part), property, isShape: owner !== undefined && isMark(sheet, owner) }));
            });
            const shapes = new Set(sheet.declared('animation', 'animation-name').flatMap((decl) => (decl.parent?.type === 'rule' && isMark(sheet, decl.parent) ? sheet.frames(decl) : [])));
            const frames = sheet.keyframes.flatMap(Nodes.descendants).flatMap((node) => (node.type === 'decl' ? [{ site: node, property: Nodes.property(node), isShape: shapes.has(node) }] : []));
            return [...transitions, ...frames].flatMap(({ site, property, isShape }) => {
                const isLayout = LAYOUT.some((pattern) => pattern.test(property)) || (isShape && TRANSFORMS.test(property));
                return [...(property === 'all' ? [found('every', site)] : []), ...(isLayout ? [found(isShape || GEOMETRY.test(property) ? 'mark' : 'box', site, property)] : [])];
            });
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { animations };
