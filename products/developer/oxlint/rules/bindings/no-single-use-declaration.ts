import { defineRule, type ESTree } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPlainValue = (node: ESTree.Node | null): boolean => {
    const value = node === null ? node : Nodes.unwrap(node);
    return (value?.type === 'Literal' && !('regex' in value) && typeof value.value !== 'number') || (value?.type === 'TemplateLiteral' && value.expressions.length === 0);
};

const isPlainFunction = (node: ESTree.Node | null): boolean => Nodes.returned(node) !== undefined && Nodes.isCallable(node) && (node.typeParameters ?? null) === null;

// --- [COMPOSITION] ---------------------------------------------------------------------

const noSingleUseDeclaration = defineRule({
    meta: {
        type: 'suggestion',
        messages: { singleUse: '`{{name}}` has one reader, write its {{kind}} there' },
    },
    create: (context) => {
        const report = (node: ESTree.Node, kind: 'expression' | 'type' | 'value') => {
            const [variable] = context.sourceCode.getDeclaredVariables(node);
            const [read, ...rest] = variable === undefined ? [] : Scopes.reads(variable);
            if (variable?.defs.length !== 1 || read === undefined || rest.length > 0 || Nodes.contains(node, read) || read.parent?.type.startsWith('Export') === true || Exports.members(context.sourceCode).some(({ value }) => value === read)) {
                return;
            }
            context.report({ node: variable.identifiers[0] ?? node, messageId: 'singleUse', data: { name: variable.name, kind } });
        };
        return {
            FunctionDeclaration: (node) => {
                if (isPlainFunction(node)) {
                    report(node, 'expression');
                }
            },
            'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator) => {
                if (isPlainFunction(node.init)) {
                    report(node, 'expression');
                }
                if (isPlainValue(node.init) && node.parent.parent?.type === 'Program') {
                    report(node, 'value');
                }
            },
            'Program > TSTypeAliasDeclaration': (node: ESTree.TSTypeAliasDeclaration) => {
                if ((node.typeParameters ?? null) === null) {
                    report(node, 'type');
                }
            },
            'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration) => {
                if ((node.typeParameters ?? null) === null && !/\bthis\b/u.test(context.sourceCode.getText(node.body))) {
                    report(node, 'type');
                }
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noSingleUseDeclaration };
