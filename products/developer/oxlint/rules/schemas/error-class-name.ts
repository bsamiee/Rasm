import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const extended = (node: ESTree.Node, heritage: ESTree.Node): boolean => node === heritage || (node.parent !== null && ((node.parent.type === 'CallExpression' && node.parent.callee === node) || (node.parent.type === 'TSInstantiationExpression' && node.parent.expression === node)) && extended(node.parent, heritage));

// --- [COMPOSITION] ---------------------------------------------------------------------

const errorClassName = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Require the `Error` suffix on error classes', recommended: 'recommended' },
        messages: {
            suffix: 'Error class `{{name}}` takes the suffix `Error`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () =>
                Members.uses(sourceCode, { Cause: ['YieldableError'], Data: ['Error', 'TaggedError'], Schema: ['Error', 'TaggedError'] })
                    .flatMap((member) => {
                        const owner = Nodes.closest(member, Nodes.isClass);
                        return owner?.superClass !== null && owner?.superClass !== undefined && owner.id !== null && !owner.id.name.endsWith('Error') && extended(member, owner.superClass) ? [owner.id] : [];
                    })
                    .forEach((node) => context.report({ node, messageId: 'suffix', data: { name: node.name } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { errorClassName };
