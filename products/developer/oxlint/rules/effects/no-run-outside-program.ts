import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noRunOutsideProgram = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report a program run where its module can be imported', recommended: 'recommended' },
        messages: {
            outside: '`{{name}}` runs where a module can be imported, call it in the last statement of a module exporting nothing, or under `if (import.meta.main)`',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        const isEntry = (node: ESTree.Node): boolean => {
            const { parent } = node;
            const isGuarded = parent?.type === 'IfStatement' && parent.consequent === node && parent.parent.type === 'Program';
            return (
                (isGuarded && sourceCode.getText(parent.test) === 'import.meta.main') ||
                (parent?.type === 'Program' && node.type === 'ExpressionStatement' && !parent.body.some(({ type }) => type.startsWith('Export'))) ||
                (!isGuarded && parent !== null && parent.type !== 'Program' && isEntry(parent))
            );
        };
        return {
            Program: () =>
                Members.uses(sourceCode, { BrowserRuntime: ['runMain'], BunRuntime: ['runMain'], NodeRuntime: ['runMain'] })
                    .filter((member) => !isEntry(member))
                    .forEach((node) => context.report({ node, messageId: 'outside', data: { name: sourceCode.getText(node) } })),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noRunOutsideProgram };
