import { defineRule, type ESTree, type SourceCode } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOOPS = new Set(['DoWhileStatement', 'ForInStatement', 'ForOfStatement', 'ForStatement', 'WhileStatement']);
const SIMPLE_SCHEMAS = ['Array', 'Literal', 'Literals', 'NonEmptyArray', 'NullOr', 'Option', 'UndefinedOr', 'optional', 'optionalKey'];
const TABLE_RUNNERS = new Set(['each', 'for']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isPlainValue = (node: ESTree.Node | null): boolean => {
    const value = node === null ? node : Nodes.unwrap(node);
    return (value?.type === 'Literal' && !('regex' in value) && typeof value.value !== 'number') || (value?.type === 'TemplateLiteral' && value.expressions.length === 0);
};

const isPlainFunction = (node: ESTree.Node | null): boolean => Nodes.returned(node) !== undefined && Nodes.isCallable(node) && (node.typeParameters ?? null) === null;

const isConfigValue = (sourceCode: SourceCode, node: ESTree.VariableDeclarator): boolean => {
    if ((node.id.typeAnnotation ?? null) !== null || node.init === null || node.init.type === 'TSSatisfiesExpression') {
        return false;
    }
    const value = Nodes.unwrap(node.init);
    return value.type === 'ArrayExpression' || value.type === 'ObjectExpression' || (value.type === 'NewExpression' && value.callee.type === 'Identifier' && value.callee.name === 'Set') || (value.type === 'CallExpression' && Members.is(sourceCode, value.callee, { Schema: SIMPLE_SCHEMAS }));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noSingleUseDeclaration = defineRule({
    meta: {
        type: 'suggestion',
        messages: { singleUse: '`{{name}}` has one reader, write its {{kind}} there' },
        schema: [{ type: 'object', properties: { strict: { type: 'boolean' } }, additionalProperties: false }],
        defaultOptions: [{ strict: false }],
    },
    create: (context) => {
        const { sourceCode } = context;
        const [option] = context.options;
        const isStrict = typeof option === 'object' && option !== null && 'strict' in option && option['strict'] === true;
        const report = (node: ESTree.Node, kind: 'expression' | 'type' | 'value', skipHotPath = false) => {
            const [variable] = sourceCode.getDeclaredVariables(node);
            const [read, ...rest] = variable === undefined ? [] : Scopes.reads(variable);
            if (variable?.defs.length !== 1 || read === undefined || rest.length > 0 || Nodes.contains(node, read) || read.parent?.type.startsWith('Export') === true || Exports.members(sourceCode).some(({ value }) => value === read)) {
                return;
            }
            const isTestTable = Nodes.closest(read, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && TABLE_RUNNERS.has(Nodes.key(ancestor.callee) ?? '') && ancestor.arguments.some((argument) => Nodes.contains(argument, read))) !== undefined;
            if (isStrict && isTestTable) {
                return;
            }
            const isTypeQuery = Nodes.closest(read, (ancestor): ancestor is ESTree.TSTypeQuery => ancestor.type === 'TSTypeQuery') !== undefined;
            const isDeferred = Nodes.closest(read, Nodes.isCallable) !== undefined || Nodes.closest(read, (ancestor): ancestor is ESTree.Node => LOOPS.has(ancestor.type)) !== undefined;
            if (skipHotPath && (isDeferred || isTypeQuery)) {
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
                if (node.parent.parent?.type === 'Program') {
                    if (isPlainValue(node.init)) {
                        report(node, 'value');
                    }
                    if (isStrict && !isPlainValue(node.init) && isConfigValue(sourceCode, node)) {
                        report(node, 'value', true);
                    }
                }
            },
            'Program > TSTypeAliasDeclaration': (node: ESTree.TSTypeAliasDeclaration) => {
                if (isStrict || (node.typeParameters ?? null) === null) {
                    report(node, 'type');
                }
            },
            'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration) => {
                if ((node.typeParameters ?? null) === null && !/\bthis\b/u.test(sourceCode.getText(node.body))) {
                    report(node, 'type');
                }
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noSingleUseDeclaration };
