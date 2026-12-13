import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETTLERS = new Set(['catch', 'finally', 'then']);
const PUBLISHES = { Queue: ['end', 'endUnsafe', 'fail', 'failCause', 'failCauseUnsafe', 'failUnsafe', 'offer', 'offerAll', 'offerAllUnsafe', 'offerUnsafe'] };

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
                    const effect = Members.isCore(sourceCode, member, { Effect: ['callback'] });
                    const stream = Members.isCore(sourceCode, member, { Stream: ['callback'] });
                    const reads = Nodes.isCallable(register) && (effect || stream) ? Scopes.reads(Scopes.declared(sourceCode, register.params[0])) : [];
                    const settling = reads
                        .flatMap((read) => Scopes.uses(sourceCode, read))
                        .flatMap((read) => {
                            const operation = read.parent?.type === 'CallExpression' ? read.parent : undefined;
                            const callsResume = effect && operation?.callee === read;
                            const passesResume = effect && operation?.arguments.some((argument) => argument === read) === true;
                            const publishes = stream && operation?.arguments[0] === read && Members.isCore(sourceCode, operation.callee, PUBLISHES);
                            const callback = callsResume || publishes ? Nodes.closest(read, Nodes.isCallable) : undefined;
                            return [passesResume ? operation : undefined, callback?.parent];
                        });
                    return [...new Set(settling.filter(Nodes.is('CallExpression')))];
                })
                .flatMap((node) => (SETTLERS.has(Nodes.key(node.callee) ?? '') ? [{ node, messageId: 'settled' }] : [])),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPromiseInCallback };
