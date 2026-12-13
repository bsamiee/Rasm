import { Array, Option, Record } from 'effect';
import { Container, type Declaration, Rule } from 'postcss';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Scope = { readonly element: readonly Container[]; readonly inherited: readonly Container[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CLIPPING = new Set(['hidden', 'clip']);
const OVERFLOW_PROPS = new Set(['overflow', 'overflow-inline']);
const NO_WRAP = { 'white-space': new Set(['nowrap', 'pre']), 'text-wrap': new Set(['nowrap']), 'text-wrap-mode': new Set(['nowrap']) } as const;
const CLAMP_PROPS = new Set(['line-clamp', '-webkit-line-clamp']);
const UNCLAMPED = new Set(['none', 'initial', 'inherit', 'unset', 'revert', 'revert-layer']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const lead = (decl: Declaration): Option.Option<string> => Array.head(Value.significant(Value.of(decl))).pipe(Option.flatMap(Value.ident));

const CONTRACT = [
    {
        missing: 'overflow/overflow-inline (hidden or clip)',
        holds: ({ element }: Scope): boolean => element.some((container) => Sheet.declarations(container).some((decl) => OVERFLOW_PROPS.has(decl.prop.toLowerCase()) && Option.exists(lead(decl), (ident) => CLIPPING.has(ident)))),
    },
    {
        missing: 'white-space/text-wrap nowrap or line-clamp',
        holds: ({ element, inherited }: Scope): boolean =>
            Record.toEntries(NO_WRAP).some(([prop, values]) =>
                Array.findFirst([...element, ...inherited], (container) => Option.fromNullishOr(Sheet.declarations(container).findLast((decl) => decl.prop.toLowerCase() === prop))).pipe(Option.exists((decl) => !values.isDisjointFrom(Value.idents(decl)))),
            ) || [...element, ...inherited].some((container) => Sheet.declarations(container).some((decl) => CLAMP_PROPS.has(decl.prop.toLowerCase()) && !Option.exists(lead(decl), (ident) => UNCLAMPED.has(ident)))),
    },
] as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireEllipsisContract = LintRule.make({
    name: 'require-ellipsis-contract',
    url: 'https://developer.mozilla.org/en-US/docs/Web/CSS/text-overflow',
    messages: {
        rejected: (missing: string) => `"text-overflow: ellipsis" requires ${missing} to truncate text`,
    },
    options: {},
    compile: (options) => options,
    check: ({ sheet }) =>
        sheet.declarations
            .filter((decl) => decl.prop.toLowerCase() === 'text-overflow' && Value.idents(decl).has('ellipsis'))
            .flatMap((decl) => {
                const [own, outer] = Array.span(Sheet.ancestors(decl), (node) => !(node instanceof Rule));
                const between = own.filter((node): node is Container => node instanceof Container);
                const scope = Option.match(
                    Array.findFirst(outer, (node): node is Rule => node instanceof Rule),
                    {
                        onNone: (): Scope => ({ element: between, inherited: [] }),
                        onSome: (rule): Scope => {
                            const { element, enclosing } = Sheet.related(rule);
                            return { element: [...between, ...element], inherited: enclosing };
                        },
                    },
                );
                return Array.match(
                    CONTRACT.filter(({ holds }) => !holds(scope)).map(({ missing }) => missing),
                    { onEmpty: Array.empty, onNonEmpty: (missing) => [{ node: decl, message: 'rejected' as const, args: [missing.join(' and ')] as const }] },
                );
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireEllipsisContract };
