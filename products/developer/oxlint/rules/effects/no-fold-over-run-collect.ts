import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noFoldOverRunCollect = defineRule({
    meta: {
        type: 'problem',
        messages: {
            copied: '`Stream.runCollect` already returns an array, use it without the copy',
            folded: 'Every element is held to compute one value, fold the stream with `Stream.mkString`, `runCount`, `runHead`, `runLast`, or `runFold`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const isFold = (node: ESTree.Node | undefined): boolean => {
            const member = node?.type === 'CallExpression' ? node.callee : node;
            const returned = Nodes.returned(node);
            const read = returned?.type === 'CallExpression' ? returned.callee : returned;
            const parameter = Nodes.isCallable(node) ? node.params[0] : undefined;
            const isOwnList = read?.type === 'MemberExpression' && read.object.type === 'Identifier' && parameter?.type === 'Identifier' && read.object.name === parameter.name;
            return Members.is(sourceCode, member, { Array: ['head', 'join', 'last', 'reduce'] }) || (isOwnList && ['0', 'at', 'join', 'length', 'reduce'].includes(Nodes.key(read) ?? ''));
        };
        return {
            Program: () =>
                Members.uses(sourceCode, { Stream: ['runCollect'] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const collected = step?.node ?? member;
                    const next = Pipes.next(sourceCode, collected);
                    const { parent } = collected;
                    const holder = parent?.type === 'YieldExpression' ? parent.parent : parent;
                    if (Members.is(sourceCode, next?.callee, { Effect: ['map'] }) && isFold(next?.rest[0])) {
                        context.report({ node: next?.node ?? collected, messageId: 'folded' });
                    }
                    const isCopy = holder?.type === 'CallExpression' && holder.arguments.length === 1 && (Members.is(sourceCode, holder.callee, { Array: ['fromIterable'] }) || (Nodes.key(holder.callee) === 'from' && Members.of(sourceCode, holder.callee) === undefined));
                    if (isCopy || (holder?.type === 'SpreadElement' && holder.parent.type === 'ArrayExpression' && holder.parent.elements.length === 1)) {
                        context.report({ node: holder, messageId: 'copied' });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noFoldOverRunCollect };
