import { Members } from '#/ast/members';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ABSENCE = new Map([
    ['fromUndefinedOr', '=== undefined'],
    ['fromNullOr', '=== null'],
    ['fromNullishOr', '== null'],
]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferUndefinedOr = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a temporary `Option` around a value already using `undefined` or `null` for absence',
    messages: {
        coalesce: 'Option.fromNullishOr already treats null and undefined as absent. Drop the redundant fallback',
        wrapped: 'The `Option` lives for one match. Call `UndefinedOr.match({{value}}, { onUndefined, onDefined })`',
        mapped: 'The `Option` lives for one projection. Call `UndefinedOr.map({{value}}, project)`',
        direct: 'The `Option` round trip returns `{{value}}` unchanged',
        nullish: 'The `Option` round trip only normalizes absence. Test `{{value}}` with `{{absent}}` and choose `{{fallback}}` for the absent case',
        fallback: 'The `Option` lives for one fallback. Choose the supplied fallback when `{{value}}` satisfies `{{absent}}`, keeping it lazy',
        presence: 'The `Option` lives for one presence test. Compare `{{value}}` directly with `{{comparison}}`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Option: [...ABSENCE.keys()] }).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                const next = step === undefined ? undefined : Pipes.next(sourceCode, step.node);
                const option = Members.of(sourceCode, next?.callee);
                const from = Members.of(sourceCode, member)?.name ?? '';
                const input = step?.subject;
                const coalesces = input?.type === 'LogicalExpression' && input.operator === '??' && ((input.right.type === 'Literal' && input.right.value === null) || Scopes.isGlobal(sourceCode, input.right, 'undefined')) && Members.isCore(sourceCode, member, { Option: ['fromNullishOr'] });
                const absent = ABSENCE.get(from);
                const fallback = option?.name === 'getOrNull' ? 'null' : 'undefined';
                const comparison = option?.name === 'isSome' ? absent?.replace('==', '!=') : absent;
                const terminal = next === undefined || option?.name !== 'map' ? undefined : Pipes.next(sourceCode, next.node);
                const projected = terminal?.rest.length === 0 && Members.is(sourceCode, terminal.callee, { Option: ['getOrUndefined'] });
                const unary = next?.rest.length === 0;
                const binary = next?.rest.length === 1 && next.rest[0]?.type !== 'SpreadElement';
                const unwrap = unary && (option?.name === 'getOrUndefined' || option?.name === 'getOrNull');
                const selected = (
                    [
                        [unwrap && absent === `=== ${fallback}`, 'direct'],
                        [unwrap, 'nullish'],
                        [unary && (option?.name === 'isSome' || option?.name === 'isNone'), 'presence'],
                        [binary && option?.name === 'getOrElse', 'fallback'],
                        [binary && from === 'fromUndefinedOr' && option?.name === 'match', 'wrapped'],
                        [binary && from === 'fromUndefinedOr' && projected, 'mapped'],
                    ] as const
                ).find(([matches]) => matches)?.[1];
                const roundTrip =
                    step?.subject !== undefined && step.subject.type !== 'SpreadElement' && step.rest.length === 0 && (step.node.type !== 'CallExpression' || !step.node.optional) && next?.node.parent?.type !== 'ChainExpression' && option?.module === 'Option' && selected !== undefined
                        ? [{ node: step.node, messageId: selected, data: { value: sourceCode.getText(step.subject), fallback, absent, comparison } }]
                        : [];
                return [roundTrip, input !== undefined && coalesces && roundTrip.length === 0 ? [{ node: input, messageId: 'coalesce' }] : []];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferUndefinedOr };
