import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Pipes } from '#/ast/pipes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferUndefinedOr = defineRule({
    meta: {
        type: 'suggestion',
        messages: { wrapped: 'The `Option` lives for one match, call `UndefinedOr.match({{value}}, { onUndefined, onDefined })`' },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Option: ['fromUndefinedOr'] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    if (step?.subject !== undefined && Members.is(sourceCode, Pipes.next(sourceCode, step.node)?.callee, { Option: ['match'] })) {
                        context.report({ node: step.node, messageId: 'wrapped', data: { value: sourceCode.getText(step.subject) } });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferUndefinedOr };
