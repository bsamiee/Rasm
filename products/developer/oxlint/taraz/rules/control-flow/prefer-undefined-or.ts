import { Members } from '#/ast/members';
import { Pipes } from '#/ast/pipes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferUndefinedOr = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report an `Option` built from an optional value only to be matched once',
    messages: { wrapped: 'The `Option` lives for one match, call `UndefinedOr.match({{value}}, { onUndefined, onDefined })`' },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Option: ['fromUndefinedOr'] }).flatMap((member) => {
                const step = Pipes.applied(sourceCode, member);
                return step?.subject !== undefined && Members.is(sourceCode, Pipes.next(sourceCode, step.node)?.callee, { Option: ['match'] }) ? [{ node: step.node, messageId: 'wrapped', data: { value: sourceCode.getText(step.subject) } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferUndefinedOr };
