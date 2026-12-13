import { defineRule, type ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPackedBinding = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report an array literal destructured only to bind its elements at once', recommended: 'recommended' },
        fixable: 'code',
        messages: {
            packed: 'The array only groups {{count}} separate values to bind them at once, bind each with its own `const`',
            dropped: 'The array runs {{count}} values and binds {{bound}}, bind each read value with its own `const` and keep every other call as a statement in its place',
        },
    },
    create: (context) => ({
        'VariableDeclaration[declarations.length=1] > VariableDeclarator[id.type="ArrayPattern"]': (node: ESTree.VariableDeclarator & { readonly id: ESTree.ArrayPattern; readonly parent: ESTree.VariableDeclaration }) => {
            const { id, init, parent } = node;
            const values = init === null ? init : Nodes.unwrap(init);
            if (values?.type === 'ArrayExpression' && values.elements.every((element) => element !== null && element.type !== 'SpreadElement')) {
                context.report({
                    node,
                    messageId: id.elements.length < values.elements.length ? 'dropped' : 'packed',
                    data: { count: values.elements.length, bound: id.elements.length },
                    fix: (fixer) => {
                        const isConst = init?.type === 'TSAsExpression';
                        const pairs = id.elements.map((element, position) => ({ element, value: values.elements[position] ?? null }));
                        return (id.typeAnnotation ?? null) === null && pairs.length === values.elements.length && pairs.every(({ element }) => element !== null && element.type !== 'RestElement' && element.type !== 'AssignmentPattern')
                            ? fixer.replaceText(parent, pairs.map(({ element, value }) => `${parent.kind} ${context.sourceCode.getText(element)} = ${context.sourceCode.getText(value)}${isConst && (value?.type === 'ArrayExpression' || value?.type === 'ObjectExpression') ? ' as const' : ''};`).join('\n'))
                            : null;
                    },
                });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPackedBinding };
