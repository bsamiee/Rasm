import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FOLDS = new Set(['0', 'at', 'join', 'length', 'reduce']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noFoldOverRunCollect = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a collected stream copied or folded in place of a stream fold',
    messages: {
        copied: '`Stream.runCollect` already returns an array, use it without the copy',
        folded: 'Every element is held to compute one value, fold the stream with `Stream.mkString`, `runCount`, `runHead`, `runLast`, or `runFold`',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Stream: ['runCollect'] }).flatMap((member) => {
                const collected = Pipes.applied(sourceCode, member)?.node ?? member;
                const next = Pipes.next(sourceCode, collected);
                const fold = Members.is(sourceCode, next?.callee, { Effect: ['map'] }) ? next?.rest[0] : undefined;
                const read = Nodes.head(Nodes.returned(fold));
                const [parameter] = Nodes.isCallable(fold) ? fold.params : [];
                const isOwnFold = read?.type === 'MemberExpression' && FOLDS.has(Nodes.key(read) ?? '') && Scopes.reads(Scopes.declared(sourceCode, parameter)).includes(read.object);
                const { parent } = collected;
                const holder = parent?.type === 'YieldExpression' ? parent.parent : parent;
                const isCopy = holder?.type === 'CallExpression' && holder.arguments.length === 1 && (Members.is(sourceCode, holder.callee, { Array: ['fromIterable'] }) || (Nodes.key(holder.callee) === 'from' && Members.of(sourceCode, holder.callee) === undefined));
                const isSpread = holder?.type === 'SpreadElement' && holder.parent.type === 'ArrayExpression' && holder.parent.elements.length === 1;
                return [
                    ...(next !== undefined && (isOwnFold || Members.is(sourceCode, Nodes.head(fold), { Array: ['head', 'join', 'last', 'reduce'] })) ? [{ node: next.node, messageId: 'folded' }] : []),
                    ...(holder !== null && (isCopy || isSpread) ? [{ node: holder, messageId: 'copied' }] : []),
                ];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFoldOverRunCollect };
