import { defineRule } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNNER = /^run(?:Callback|Fork|Promise|PromiseExit|Sync|SyncExit)$/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNestedRun = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a runtime started inside an effect callback', recommended: 'recommended' },
        messages: {
            nested: '`{{name}}` starts a second runtime inside an effect callback, return the effect through `flatMap`, `suspend`, or `yield*`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Effect: RUNNER })
                    .filter((member) => {
                        const callback = Nodes.closest(member, Nodes.isCallable);
                        const holder = callback?.parent.type === 'Property' ? callback.parent.parent.parent : callback?.parent;
                        const callee = holder?.type === 'CallExpression' ? holder.callee : undefined;
                        const host = Members.carrier(sourceCode, callee?.type === 'CallExpression' ? callee.callee : callee);
                        return member.parent?.type === 'CallExpression' && member.parent.callee === member && callback?.generator === false && host !== undefined && !RUNNER.test(host.name);
                    })
                    .forEach((member) => context.report({ node: member, messageId: 'nested', data: { name: sourceCode.getText(member) } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedRun };
