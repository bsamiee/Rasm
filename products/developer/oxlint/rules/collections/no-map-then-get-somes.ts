import { defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isMapCall = (sourceCode: SourceCode, node: ESTree.Node | undefined): boolean => {
    if (node?.type !== 'CallExpression') {
        return false;
    }
    const callee = node.callee.type === 'CallExpression' ? node.callee.callee : node.callee;
    if (Members.is(sourceCode, callee, { Array: ['map'] })) {
        return true;
    }
    return node.callee.type === 'MemberExpression' && Nodes.key(node.callee) === 'map' && Members.of(sourceCode, node.callee) === undefined;
};

const priorInFlow = (sourceCode: SourceCode, node: ESTree.Node): ESTree.Node | undefined => {
    const { parent } = node;
    if (parent?.type !== 'CallExpression' || !Members.is(sourceCode, parent.callee, { Function: ['flow'] })) {
        return undefined;
    }
    const steps: readonly ESTree.Node[] = parent.arguments;
    const position = steps.indexOf(node);
    return position > 0 ? parent.arguments[position - 1] : undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noMapThenGetSomes = defineRule({
    meta: {
        type: 'problem',
        messages: {
            twoPass: 'Mapping to `Option` and collecting with `Array.getSomes` walks the list twice, fuse both steps into `Array.filterMap`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Array: ['getSomes'] }).forEach((member) => {
                    const step = Pipes.applied(sourceCode, member);
                    const subject = step?.subject ?? priorInFlow(sourceCode, member);
                    if (isMapCall(sourceCode, subject)) {
                        context.report({ node: step?.node ?? member, messageId: 'twoPass' });
                    }
                }),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noMapThenGetSomes };
