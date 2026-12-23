import { Array } from 'effect';
import type { Declaration } from 'postcss';
import stylelint from 'stylelint';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { LintRule } from '#/lint-rule';

// --- [VALUES] --------------------------------------------------------------------------

const LONGHANDS = new Map<string, ReadonlySet<string>>(stylelint.reference.longhandSubPropertiesOfShorthandProperties);
const RESETS = new Map<string, readonly string[]>([
    ['animation', ['animation-timeline', 'animation-range', 'animation-range-start', 'animation-range-end']],
    ['animation-range', ['animation-range-start', 'animation-range-end']],
    ['columns', ['column-height', 'column-wrap']],
    ['container', ['container-name', 'container-type']],
    ['offset', ['offset-anchor', 'offset-distance', 'offset-path', 'offset-position', 'offset-rotate']],
    ['position-try', ['position-try-fallbacks', 'position-try-order']],
    ['scroll-timeline', ['scroll-timeline-axis', 'scroll-timeline-name']],
    ['text-box', ['text-box-edge', 'text-box-trim']],
    ['text-wrap', ['text-wrap-mode', 'text-wrap-style']],
    ['transition', ['transition-behavior']],
    ['view-timeline', ['view-timeline-axis', 'view-timeline-inset', 'view-timeline-name']],
    ['white-space', ['text-wrap-mode', 'white-space-collapse']],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isLater = (later: Declaration, decl: Declaration): boolean => (later.source?.start?.offset ?? 0) > (decl.source?.start?.offset ?? 0) && (later.important === true || decl.important !== true);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noOverriddenDeclarations = LintRule.make(import.meta.url, {
    messages: { reset: (longhand: string, shorthand: string) => `"${shorthand}" below resets "${longhand}". Move "${longhand}" after it`, startingStyle: (property: string, later: string) => `"${later}" below overrides "${property}" in this @starting-style. Move @starting-style after it` },
    options: {},
    check: ({ sheet, found }) => [
        ...[...RESETS].flatMap(([shorthand, longhands]) =>
            sheet.declared(shorthand).flatMap((later) =>
                sheet
                    .declared(...longhands)
                    .filter((decl) => decl.parent === later.parent && isLater(later, decl))
                    .map((decl) => found('reset', decl, Sheet.property(decl), shorthand)),
            ),
        ),
        ...sheet
            .at('starting-style')
            .flatMap(Sheet.descendants)
            .filter((node) => node.type === 'decl')
            .flatMap((decl) => {
                const property = Sheet.property(decl);
                return Selector.owner(decl)
                    .pipe(Array.fromOption)
                    .flatMap((rule) => sheet.selecting(Selector.of(rule).canonical))
                    .filter((rule) => Sheet.covers(rule, decl) && !Sheet.guards(rule).some(Sheet.isAt('starting-style')))
                    .flatMap(Sheet.declarations)
                    .filter((later) => {
                        const name = Sheet.property(later);
                        return isLater(later, decl) && (name === 'all' ? !Sheet.isCustom(decl) && property !== 'direction' && property !== 'unicode-bidi' : name === property || LONGHANDS.get(name)?.has(property) === true || RESETS.get(name)?.includes(property) === true);
                    })
                    .slice(0, 1)
                    .map((later) => found('startingStyle', decl, property, Sheet.property(later)));
            }),
    ],
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noOverriddenDeclarations };
