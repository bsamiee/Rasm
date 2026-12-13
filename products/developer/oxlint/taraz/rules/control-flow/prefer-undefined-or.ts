import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferUndefinedOr = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a temporary `Option` around a value already using `undefined` or `null` for absence',
    messages: {
        wrapped: 'The `Option` lives for one match. Call `UndefinedOr.match({{value}}, { onUndefined, onDefined })`',
        mapped: 'The `Option` lives for one projection. Call `UndefinedOr.map({{value}}, project)`',
        direct: 'The `Option` round trip returns `{{value}}` unchanged',
        nullish: 'The `Option` round trip only normalizes absence. Use `{{value}} ?? {{fallback}}`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Option: ['fromNullishOr', 'fromUndefinedOr'] }).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                const next = step === undefined ? undefined : Pipes.next(sourceCode, step.node);
                const option = Members.of(sourceCode, next?.callee);
                const undefinedOnly = Members.is(sourceCode, member, { Option: ['fromUndefinedOr'] });
                const fallback = option?.name === 'getOrNull' ? 'null' : 'undefined';
                const mapped = next !== undefined && option?.name === 'map' && Members.is(sourceCode, Pipes.next(sourceCode, next.node)?.callee, { Option: ['getOrUndefined'] });
                const selected = (
                    [
                        [undefinedOnly && option?.name === 'match', 'wrapped'],
                        [undefinedOnly && mapped, 'mapped'],
                        [undefinedOnly && option?.name === 'getOrUndefined', 'direct'],
                        [option?.name === 'getOrNull' || option?.name === 'getOrUndefined', 'nullish'],
                    ] as const
                ).find(([select]) => select)?.[1];
                return step?.subject !== undefined && step.subject.type !== 'SpreadElement' && option?.module === 'Option' && selected !== undefined
                    ? [{ node: step.node, messageId: selected, data: { value: Rule.operand(sourceCode, step.subject, selected === 'nullish' ? Nodes.precedence({ type: 'LogicalExpression', operator: '&&' }) + 1 : undefined), fallback } }]
                    : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferUndefinedOr };
