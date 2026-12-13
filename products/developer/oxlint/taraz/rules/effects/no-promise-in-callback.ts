import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETTLERS = new Set(['catch', 'finally', 'then']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPromiseInCallback = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a promise settled by hand into an effect callback',
    messages: {
        settled: 'A promise is settled into the callback by hand, return it from `Effect.tryPromise`, or feed `Stream.fromAsyncIterable` or `Queue.into`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['callback'], Stream: ['callback'] })
                .flatMap((member) => {
                    const [register] = Nodes.call(member)?.arguments ?? [];
                    return Nodes.isCallable(register) ? Scopes.reads(Scopes.declared(sourceCode, register.params[0])) : [];
                })
                .flatMap((read) => {
                    const settler = Nodes.closest(read, Nodes.isCallable)?.parent;
                    return settler?.type === 'CallExpression' && SETTLERS.has(Nodes.key(settler.callee) ?? '') ? [{ node: settler, messageId: 'settled' }] : [];
                }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPromiseInCallback };
