import type { ComponentValue } from '@csstools/css-parser-algorithms';
import type { Lexer } from 'css-tree';
import { Array } from 'effect';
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
const DISCRETE = ['content-visibility', 'display', 'overlay'];

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMark = (sheet: Stylesheet, rule: Rule): boolean => Selector.of(rule).subjects?.isSubsetOf(MARKS) === true || sheet.related(rule).element.some((entry) => Nodes.declarations(entry).some((decl) => GEOMETRY.test(Nodes.property(decl))));

const readTargets = (tokens: readonly ComponentValue[], lexer: Lexer) => {
    const targets = tokens
        .flatMap((part) => (Value.isCall('if')(part) ? Value.alternatives(part).flatMap(Value.significant) : [part]))
        .flatMap((part) => {
            const property = Value.ident(part);
            return property === undefined || Value.matches(lexer, 'easing-function', [part]) || Value.matches(lexer, 'transition-behavior-value', [part]) ? [] : [{ part, property }];
        });
    return targets.length > 0 || tokens.some(Value.isSubstitution) ? targets : tokens.slice(0, 1).map((part) => ({ part, property: 'all' }));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const animations = [
    defineRule('no-discrete-starting-style', {
        messages: { rejected: (property: string) => `The transition of "${property}" lacks allow-discrete. Add it to transition this discrete property or remove the property from the transition` },
        check: ({ sheet, lexer, report }) =>
            sheet.at('starting-style').flatMap((atRule) => {
                const targets = new Set(Array.flatMapNullishOr(Nodes.nestedDeclarations(atRule), Nodes.owner));
                const missing = targets
                    .values()
                    .flatMap((target) => {
                        const declarations = sheet
                            .related(target)
                            .element.filter((rule) => Nodes.covers(rule, target) && !Nodes.guards(rule).some(Nodes.isAt('starting-style')))
                            .flatMap(Nodes.declarations)
                            .toSorted((left, right) => Nodes.offset(left) - Nodes.offset(right));
                        const transitions = Stylesheet.transitions(declarations).flatMap(({ tokens, isDiscrete, isInstant }) => readTargets(tokens, lexer).map(({ property }) => ({ property, isDiscrete, isInstant })));
                        return DISCRETE.filter((name) => {
                            const last = transitions.findLast(({ property }) => property === name || property === 'all');
                            return last?.property === name && !last.isDiscrete && !last.isInstant;
                        });
                    })
                    .next().value;
                return missing === undefined ? [] : [report('rejected', atRule, missing)];
            }),
    }),

    defineRule('no-layout-animation', {
        messages: {
            box: (property: string) => `Animating "${property}" lays the page out again in every frame. Animate translate, scale, opacity or clip-path`,
            mark: (property: string) => `Animating "${property}" of a shape lays its <svg> out again in every frame. Animate its opacity, colors, clip-path or stroke-dashoffset, or move the whole <svg>`,
            every: 'This transition animates every property that changes, layout included. Name the properties it animates',
        },
        check: ({ sheet, lexer, report }) => {
            const transitions = sheet.transitions.flatMap(({ value, tokens, isInstant }) => {
                const owner = Nodes.owner(value.node);
                const targets = isInstant || Nodes.guards(value.node).some(Nodes.isAt('starting-style')) ? [] : readTargets(tokens, lexer);
                return targets.map(({ part, property }) => ({ site: value.on(part), property, isShape: owner !== undefined && isMark(sheet, owner) }));
            });
            const shapes = new Set(
                sheet.declared('animation', 'animation-name').flatMap((decl) => {
                    const owner = Nodes.owner(decl);
                    return owner !== undefined && isMark(sheet, owner) ? sheet.frames(decl) : [];
                }),
            );
            const frames = sheet.keyframes.flatMap(Nodes.nestedDeclarations).map((decl) => ({ site: decl, property: Nodes.property(decl), isShape: shapes.has(decl) }));
            return [...transitions, ...frames].flatMap(({ site, property, isShape }) => {
                const isLayout = LAYOUT.some((pattern) => pattern.test(property)) || (isShape && TRANSFORMS.test(property));
                return [...(property === 'all' ? [report('every', site)] : []), ...(isLayout ? [report(isShape || GEOMETRY.test(property) ? 'mark' : 'box', site, property)] : [])];
            });
        },
    }),
];

// --- [EXPORTS] -------------------------------------------------------------------------

export { animations };
