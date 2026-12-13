import type { ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const isStatementList = Nodes.is('BlockStatement', 'Program', 'StaticBlock', 'SwitchCase', 'TSModuleBlock');
const isComposite = Nodes.is('ArrayExpression', 'ObjectExpression');

// --- [COMPOSITION] ---------------------------------------------------------------------

const noPackedBinding = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report an array literal destructured only to bind its elements at once',
    fixable: 'code',
    messages: {
        packed: 'The array only groups {{count}} separate values to bind them at once, bind each with its own `const`',
        dropped: 'The array runs {{count}} values and binds {{bound}}, bind each read value with its own `const` and keep every other call as a statement in its place',
    },
    check: {
        'VariableDeclaration[declarations.length=1] > VariableDeclarator[id.type="ArrayPattern"]': (node: ESTree.VariableDeclarator & { readonly id: ESTree.ArrayPattern; readonly parent: ESTree.VariableDeclaration }, { sourceCode }) => {
            const { id, init, parent } = node;
            const values = init === null ? undefined : Nodes.unwrap(init);
            const isConst = init?.type === 'TSAsExpression' && init.typeAnnotation.type === 'TSTypeReference' && init.typeAnnotation.typeName.type === 'Identifier' && init.typeAnnotation.typeName.name === 'const';
            const lines =
                values?.type === 'ArrayExpression'
                    ? id.elements.flatMap((element, position) => {
                          const value = values.elements[position];
                          return element === null || element.type === 'RestElement' || element.type === 'AssignmentPattern' || value === null || value === undefined || value.type === 'SpreadElement'
                              ? []
                              : [`${parent.kind} ${sourceCode.getText(element)} = ${Rule.operand(sourceCode, value)}${isConst && isComposite(value) ? ' as const' : ''};`];
                      })
                    : [];
            const isFixable = (init === values || isConst) && (id.typeAnnotation ?? null) === null && isStatementList(parent.parent) && id.elements.length === lines.length;
            return values?.type === 'ArrayExpression' && values.elements.every((element) => element !== null && element.type !== 'SpreadElement')
                ? [
                      {
                          node,
                          messageId: id.elements.length < values.elements.length ? 'dropped' : 'packed',
                          data: { count: values.elements.length, bound: id.elements.length },
                          fix: isFixable && lines.length === values.elements.length ? Rule.replace(sourceCode, parent, lines.join('\n')) : undefined,
                      },
                  ]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noPackedBinding };
