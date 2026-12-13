import { defineRule, type ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isOwned = (node: ESTree.Node): boolean => {
    const { parent } = node;
    const isApplied = parent?.type === 'TSTypeParameterInstantiation' && (parent.parent.type === 'CallExpression' || parent.parent.type === 'NewExpression');
    return !isApplied && !((parent?.type === 'MethodDefinition' || parent?.type === 'PropertyDefinition') && (parent.override === true || (parent.parent.type === 'ClassBody' && parent.parent.parent.type === 'ClassDeclaration' && (parent.parent.parent.implements ?? []).length > 0)));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const maxParams = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Bound positional parameters, sending a private function back into its caller and an exported operation to one options record', recommended: 'recommended' },
        messages: {
            caller: '`{{name}}` takes {{count}} positional parameters its caller holds, rebuild the caller to perform its steps and delete it',
            options: '{{count}} positional parameters, take the subject and one record of named options, at most {{max}}',
        },
        schema: [{ type: 'integer', minimum: 1 }],
        defaultOptions: [3],
    },
    create: (context) => {
        const { sourceCode } = context;
        const report = (node: Extract<ESTree.Node, { readonly params: readonly ESTree.ParamPattern[] }>) => {
            const params = node.params.filter((param) => !(param.type === 'Identifier' && param.name === 'this')).flatMap((param) => (param.type === 'RestElement' && param.argument.type === 'ArrayPattern' ? param.argument.elements : [param]));
            const max = Number(context.options[0]);
            const isInferred = node.params.some((param) => 'typeAnnotation' in param && param.typeAnnotation === null);
            if (params.length > max && !isInferred && isOwned(node)) {
                const { parent } = node;
                const declared = parent?.type === 'VariableDeclarator' && parent.init === node && parent.id.type === 'Identifier' ? parent.id.name : Nodes.key(parent);
                const name = Nodes.isCallable(node) ? (node.id?.name ?? declared) : undefined;
                const isExported = Nodes.closest(node, Nodes.isCallable) === undefined && Exports.list(sourceCode).some((exported) => [exported.node, exported.declared].some((held) => held !== undefined && Nodes.contains(held, node)));
                context.report({ node, messageId: name === undefined || isExported ? 'options' : 'caller', data: { name, count: params.length, max } });
            }
        };
        return {
            FunctionDeclaration: report,
            FunctionExpression: report,
            ArrowFunctionExpression: report,
            TSDeclareFunction: report,
            TSEmptyBodyFunctionExpression: report,
            TSFunctionType: report,
            TSMethodSignature: report,
            TSCallSignatureDeclaration: report,
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { maxParams };
