import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RUNNER = /^run(?:Callback|Fork|Promise|PromiseExit|Sync|SyncExit)$/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noNestedRun = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a runtime started inside an effect callback',
    messages: {
        nested: '`{{name}}` starts a second runtime inside an effect callback, return the effect through `flatMap`, `suspend`, or `yield*`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: RUNNER }).flatMap((member) => {
                const callback = Nodes.closest(member, Nodes.isCallable);
                const holder = callback?.parent.type === 'Property' ? callback.parent.parent.parent : callback?.parent;
                const host = holder?.type === 'CallExpression' ? Members.carrier(sourceCode, Nodes.head(holder)) : undefined;
                return callback?.generator === false && host !== undefined && !RUNNER.test(host.name) && member.parent?.type === 'CallExpression' ? [{ node: member, messageId: 'nested', data: { name: sourceCode.getText(member) } }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noNestedRun };
