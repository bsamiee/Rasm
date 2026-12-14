import { isFunctionNode } from '@csstools/css-parser-algorithms';
import { Array, Filter, Option } from 'effect';
import type { AtRule, Declaration, Rule } from 'postcss';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OVERFLOW = new Set(['all', 'overflow', 'overflow-inline', 'overflow-block', 'overflow-x', 'overflow-y']);
const MODE = new Set(['all', 'writing-mode']);
const VISIBLE = new Set(['initial', 'unset', 'visible']);
const SCROLLLESS = new Set(['clip', 'visible']);
const CONDITIONAL = new Set(['media', 'supports', 'container', 'starting-style']);
const AXES = [
    { inline: 'overflow-x', block: 'overflow-y', modes: new Set(['horizontal-tb', 'initial', 'lr', 'lr-tb', 'rl', 'rl-tb']) },
    { inline: 'overflow-y', block: 'overflow-x', modes: new Set(['vertical-rl', 'vertical-lr', 'sideways-rl', 'sideways-lr', 'tb', 'tb-rl']) },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isVisible = (decl: Declaration): boolean => Value.significant(Value.of(decl).nodes).every((node) => Option.exists(Value.ident(node), (word) => VISIBLE.has(word)));

const hasGuard = (context: readonly AtRule[], guard: AtRule): boolean => context.some((other) => other === guard || (CONDITIONAL.has(guard.name.toLowerCase()) && other.name.toLowerCase() === guard.name.toLowerCase() && other.params === guard.params));

const policy = (declarations: readonly Declaration[], physical: string, logical: string): string | undefined => {
    const selected = Sheet.winner(declarations, 'overflow', physical, logical);
    const parts = selected === undefined ? [] : Value.significant(Value.of(selected).nodes);
    const [first, second = first] = parts;
    const word = Option.getOrUndefined(Value.ident(selected?.prop.toLowerCase() === 'overflow' && physical === 'overflow-y' ? second : first));
    return selected === undefined || (word !== undefined && VISIBLE.has(word) && !parts.some(isFunctionNode)) ? 'visible' : parts.some(isFunctionNode) ? undefined : word;
};

const isIneffective =
    (declarations: readonly Declaration[]) =>
    ({ inline, block }: (typeof AXES)[number]): boolean =>
        policy(declarations, inline, 'overflow-inline') === 'visible' && SCROLLLESS.has(policy(declarations, block, 'overflow-block') ?? '');

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireEllipsisContract = LintRule.make(import.meta.url, {
    messages: {
        rejected: 'Set non-visible inline overflow to make "text-overflow: ellipsis" take effect',
    },
    options: {},
    check: ({ sheet, references, found }) =>
        sheet
            .declared('text-overflow')
            .filter((decl) => Value.of(decl).idents.has('ellipsis') && !Sheet.guards(decl).some(Sheet.isKeyframes))
            .flatMap((decl) => {
                const ancestors = Sheet.ancestors(decl);
                const enclosing = Sheet.guards(decl);
                const [inner, [owner]] = Array.span(ancestors, (node) => node.type !== 'rule');
                const family = owner?.type === 'rule' ? Selector.of(owner).canonical : undefined;
                const [comparable, uncertain] = Array.partition(
                    owner?.type === 'rule' ? sheet.related(owner).element : [],
                    Filter.fromPredicate((rule: Rule) => {
                        const context = Sheet.guards(rule);
                        return Selector.of(rule).canonical === family && context.every((guard) => hasGuard(enclosing, guard)) && enclosing.every((guard) => hasGuard(context, guard) || CONDITIONAL.has(guard.name.toLowerCase()));
                    }),
                );
                const declarations = [...inner, ...comparable].flatMap(Sheet.declarations).toSorted((left, right) => (left.source?.start?.offset ?? 0) - (right.source?.start?.offset ?? 0));
                const ineffective = isIneffective(declarations);
                const writing = Sheet.winner(declarations, 'writing-mode');
                const [mode = 'initial'] = writing === undefined ? [] : [...Value.of(writing).idents, ''];
                const inherits = writing === undefined && [sheet, ...references].some((entry) => entry.declared('writing-mode').length > 0);
                const axes = AXES.filter(({ modes }) => inherits || modes.has(mode));
                const outside = [...uncertain, ...(family === undefined ? [] : references.flatMap((entry) => entry.selecting(family)))].flatMap(Sheet.declarations);
                const overridden = outside.some((entry) => (MODE.has(Sheet.property(entry)) && !AXES.every(ineffective)) || (OVERFLOW.has(Sheet.property(entry)) && !isVisible(entry)));
                return Sheet.winner(declarations, 'text-overflow') === decl && (axes.length === 0 ? AXES : axes).every(ineffective) && !overridden ? [found('rejected', decl)] : [];
            }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireEllipsisContract };
