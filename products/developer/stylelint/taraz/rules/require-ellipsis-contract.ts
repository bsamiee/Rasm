import { isFunctionNode } from '@csstools/css-parser-algorithms';
import { Array, Option } from 'effect';
import { Container, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const POTENTIALLY_CLIPS = new Set(['clip', 'hidden', 'auto', 'scroll', 'inherit', 'revert', 'revert-layer']);
const OVERFLOW = new Set(['overflow', 'overflow-inline', 'overflow-x', 'overflow-y']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireEllipsisContract = LintRule.make({
    name: 'require-ellipsis-contract',
    messages: {
        rejected: 'Set non-visible inline overflow to make "text-overflow: ellipsis" take effect',
    },
    options: {},
    compile: (options) => options,
    check: ({ sheet }) =>
        sheet.declarations
            .filter((decl) => decl.prop.toLowerCase() === 'text-overflow' && Value.idents(decl).has('ellipsis'))
            .flatMap((decl) => {
                const [inner, outer] = Array.span(Sheet.ancestors(decl), (node) => !(node instanceof Rule));
                const scopes = [...inner.filter((node): node is Container => node instanceof Container), ...Option.toArray(Array.findFirst(outer, (node): node is Rule => node instanceof Rule)).flatMap((rule) => Sheet.related(rule).element)];
                const clips = scopes.some((scope) =>
                    Map.groupBy(
                        Sheet.declarations(scope)
                            .values()
                            .filter(({ prop }) => OVERFLOW.has(prop.toLowerCase())),
                        ({ prop }) => prop.toLowerCase(),
                    )
                        .values()
                        .some((declarations) => Option.exists(Option.fromUndefinedOr(declarations.findLast(({ important }) => important) ?? declarations.at(-1)), (value) => Value.of(value).some((node) => isFunctionNode(node) || Option.exists(Value.ident(node), (name) => POTENTIALLY_CLIPS.has(name))))),
                );
                return clips ? [] : [{ node: decl, message: 'rejected' as const, args: [] as const }];
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireEllipsisContract };
