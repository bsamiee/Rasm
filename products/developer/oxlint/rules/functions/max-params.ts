import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNATURES = ['ArrowFunctionExpression', 'FunctionDeclaration', 'FunctionExpression', 'TSCallSignatureDeclaration', 'TSDeclareFunction', 'TSEmptyBodyFunctionExpression', 'TSFunctionType', 'TSMethodSignature'] as const;
const isSignature = Nodes.is(...SIGNATURES);

// --- [COMPOSITION] ---------------------------------------------------------------------

const maxParams = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Bound positional parameters, sending a private function back into its caller and an exported operation to one options record',
    messages: {
        caller: '`{{name}}` takes {{count}} positional parameters its caller holds, rebuild the caller to perform its steps and delete it',
        options: '{{count}} positional parameters, take the subject and one record of named options, at most {{max}}',
    },
    schema: [{ type: 'integer', minimum: 1 }],
    defaultOptions: [3],
    check: {
        [SIGNATURES.join(', ')]: (node, { sourceCode, options: [max] }) => {
            const declaredParams = isSignature(node) ? node.params : [];
            const params = declaredParams.filter((param) => !(param.type === 'Identifier' && param.name === 'this')).flatMap((param) => (param.type === 'RestElement' && param.argument.type === 'ArrayPattern' ? param.argument.elements : [param]));
            const isInferred = declaredParams.some((param) => 'typeAnnotation' in param && param.typeAnnotation === null);
            const { parent } = node;
            const isApplied = parent?.type === 'TSTypeParameterInstantiation' && (parent.parent.type === 'CallExpression' || parent.parent.type === 'NewExpression');
            const isInherited =
                (parent?.type === 'MethodDefinition' || parent?.type === 'PropertyDefinition') &&
                (parent.override === true || (parent.parent.type === 'ClassBody' && parent.parent.parent.type === 'ClassDeclaration' && (parent.parent.parent.implements ?? []).length > 0));
            const declared = parent?.type === 'VariableDeclarator' && parent.init === node && parent.id.type === 'Identifier' ? parent.id.name : Nodes.key(parent);
            const name = Nodes.isCallable(node) ? (node.id?.name ?? declared) : undefined;
            return params.length > Number(max) && !isInferred && !isApplied && !isInherited
                ? [
                      {
                          node,
                          messageId: name === undefined || (Nodes.closest(node, Nodes.isCallable) === undefined && Exports.list(sourceCode).some((exported) => [exported.node, exported.declared].some((held) => held !== undefined && Nodes.contains(held, node)))) ? 'options' : 'caller',
                          data: { name, count: params.length, max: Number(max) },
                      },
                  ]
                : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { maxParams };
