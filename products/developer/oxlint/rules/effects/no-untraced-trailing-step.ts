import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUntracedTrailingStep = defineRule({
    meta: {
        type: 'problem',
        messages: {
            untraced: '`{{step}}` returns no effect, so `Effect.fn` drops its span, compose `flow(Effect.fn(name)(body), {{step}})`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Effect: ['fn'] }).forEach((member) => {
                    const named = member.parent;
                    const call = named?.parent?.type === 'CallExpression' && named.parent.callee === named ? named.parent : named;
                    const last = call?.type === 'CallExpression' ? call.arguments.at(-1) : undefined;
                    const step = last?.type === 'CallExpression' ? last.callee : last;
                    if (step !== undefined && Members.is(sourceCode, step, { Layer: /./u, Stream: /./u })) {
                        context.report({ node: step, messageId: 'untraced', data: { step: sourceCode.getText(step) } });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUntracedTrailingStep };
