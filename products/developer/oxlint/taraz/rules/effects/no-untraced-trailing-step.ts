import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUntracedTrailingStep = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a trailing `Effect.fn` step returning no effect, which drops its span',
    messages: {
        untraced: '`{{step}}` returns no effect, so `Effect.fn` drops its span, compose `flow(Effect.fn(name)(body), {{step}})`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['fn'] }).flatMap((member) => {
                const named = Nodes.call(member);
                const step = Nodes.head((Nodes.call(named) ?? named)?.arguments.at(-1));
                return step !== undefined && Members.is(sourceCode, step, { Layer: /./u, Stream: /./u }) ? [{ node: step, messageId: 'untraced', data: { step: sourceCode.getText(step) } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUntracedTrailingStep };
