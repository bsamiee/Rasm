import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUntracedTrailingStep = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a trailing `Effect.fn` step returning no effect, which drops its span', recommended: 'recommended' },
        messages: {
            untraced: '`{{step}}` returns no effect, so `Effect.fn` drops its span, compose `flow(Effect.fn(name)(body), {{step}})`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Effect: ['fn'] })
                    .flatMap(({ parent }) => {
                        const call = parent?.parent?.type === 'CallExpression' && parent.parent.callee === parent ? parent.parent : parent;
                        const last = call?.type === 'CallExpression' ? call.arguments.at(-1) : undefined;
                        return (last?.type === 'CallExpression' ? last.callee : last) ?? [];
                    })
                    .filter((step) => Members.is(sourceCode, step, { Layer: /./u, Stream: /./u }))
                    .forEach((step) => context.report({ node: step, messageId: 'untraced', data: { step: sourceCode.getText(step) } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUntracedTrailingStep };
