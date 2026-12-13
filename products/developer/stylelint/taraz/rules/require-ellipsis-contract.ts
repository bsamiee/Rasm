import { isFunctionNode } from '@csstools/css-parser-algorithms';
import { Array, Filter, Match, Option, UndefinedOr } from 'effect';
import { AtRule, Container, type Declaration, Rule } from 'postcss';
import { Selector } from '#/ast/selector';
import { Sheet } from '#/ast/sheet';
import { Value } from '#/ast/value';
import { LintRule } from '#/lint-rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OVERFLOW = new Set(['all', 'overflow', 'overflow-inline', 'overflow-block', 'overflow-x', 'overflow-y']);
const INITIAL_OVERFLOW = new Set(['initial', 'unset', 'visible']);
const CONDITIONAL = new Set(['media', 'supports', 'container', 'starting-style']);
const VERTICAL = new Set(['vertical-rl', 'vertical-lr', 'sideways-rl', 'sideways-lr', 'tb', 'tb-rl']);
const HORIZONTAL = new Set(['horizontal-tb', 'initial', 'lr', 'lr-tb', 'rl', 'rl-tb']);
const AXES = [
    ['overflow-x', 'overflow-y'],
    ['overflow-y', 'overflow-x'],
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const winner = (declarations: readonly Declaration[], ...properties: readonly string[]): Declaration | undefined => {
    const matching = declarations.filter(({ prop }) => prop.toLowerCase() === 'all' || properties.includes(prop.toLowerCase()));
    return matching.findLast(({ important }) => important) ?? matching.at(-1);
};

const hasGuard = (context: readonly AtRule[], guard: AtRule): boolean => context.some((other) => other === guard || (CONDITIONAL.has(guard.name.toLowerCase()) && other.name.toLowerCase() === guard.name.toLowerCase() && other.params === guard.params));

const policy = (declarations: readonly Declaration[], physical: string, logical: string): string | undefined => {
    const selected = winner(declarations, 'overflow', physical, logical);
    return UndefinedOr.match(selected, {
        onUndefined: () => 'visible',
        onDefined: (entry) => {
            const parts = Value.significant(Value.of(entry));
            const [first, second = first] = parts;
            const keyword = entry.prop.toLowerCase() === 'overflow' && physical === 'overflow-y' ? second : first;
            return keyword === undefined || parts.some(isFunctionNode) ? undefined : Option.map(Value.ident(keyword), (word) => (INITIAL_OVERFLOW.has(word) ? 'visible' : word)).pipe(Option.getOrUndefined);
        },
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const requireEllipsisContract = LintRule.make(import.meta.url, {
    messages: {
        rejected: 'Set non-visible inline overflow to make "text-overflow: ellipsis" take effect',
    },
    options: {},
    check: ({ sheet, result }) =>
        Array.match(
            sheet.declarations.filter((decl) => decl.prop.toLowerCase() === 'text-overflow' && Value.idents(decl).has('ellipsis') && !Sheet.ancestors(decl).some(Sheet.isKeyframes)),
            {
                onEmpty: Array.empty,
                onNonEmpty: (ellipses) => {
                    const references = result.stylelint.referenceRoots.map(Sheet.index).filter((entry) => entry !== sheet);
                    const inheritsMode = [sheet, ...references].some(({ declarations }) => declarations.some(({ prop }) => prop.toLowerCase() === 'writing-mode'));
                    return ellipses.flatMap((decl) => {
                        const ancestors = Sheet.ancestors(decl);
                        const enclosing = ancestors.filter((node): node is AtRule => node instanceof AtRule);
                        const [inner, [owner]] = Array.span(ancestors, (node) => !(node instanceof Rule));
                        const family = owner instanceof Rule ? Selector.of(owner).canonical : undefined;
                        const [comparable, uncertain] = Array.partition(
                            owner instanceof Rule ? Sheet.related(owner).element : [],
                            Filter.fromPredicate((rule: Rule) => {
                                const context = Sheet.ancestors(rule).filter((node): node is AtRule => node instanceof AtRule);
                                return Selector.of(rule).canonical === family && context.every((guard) => hasGuard(enclosing, guard)) && enclosing.every((guard) => hasGuard(context, guard) || CONDITIONAL.has(guard.name.toLowerCase()));
                            }),
                        );
                        const declarations = [...inner.filter((node): node is Container => node instanceof Container), ...comparable].flatMap(Sheet.declarations).toSorted((left, right) => (left.source?.start?.offset ?? 0) - (right.source?.start?.offset ?? 0));
                        const writing = winner(declarations, 'writing-mode');
                        const modes = Match.value(writing === undefined ? undefined : Value.idents(writing).values().next().value).pipe(
                            Match.when(
                                (mode) => mode !== undefined && HORIZONTAL.has(mode),
                                () => [AXES[0]],
                            ),
                            Match.when(
                                (mode) => mode !== undefined && VERTICAL.has(mode),
                                () => [AXES[1]],
                            ),
                            Match.orElse(() => (writing === undefined && !inheritsMode ? [AXES[0]] : AXES)),
                        );
                        const ineffective = ([inline, block]: (typeof AXES)[number]): boolean => {
                            const cross = policy(declarations, block, 'overflow-block');
                            return policy(declarations, inline, 'overflow-inline') === 'visible' && (cross === 'visible' || cross === 'clip');
                        };
                        return winner(declarations, 'text-overflow') === decl &&
                            modes.every(ineffective) &&
                            ![...uncertain, ...(family === undefined ? [] : references.flatMap((entry) => entry.bySelector().get(family) ?? []))].flatMap(Sheet.declarations).some((entry) => {
                                const prop = entry.prop.toLowerCase();
                                return ((prop === 'writing-mode' || prop === 'all') && !AXES.every(ineffective)) || (OVERFLOW.has(prop) && !Value.significant(Value.of(entry)).every((node) => Option.exists(Value.ident(node), (word) => INITIAL_OVERFLOW.has(word))));
                            })
                            ? [{ node: decl, message: 'rejected' as const, args: [] as const }]
                            : [];
                    });
                },
            },
        ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { requireEllipsisContract };
