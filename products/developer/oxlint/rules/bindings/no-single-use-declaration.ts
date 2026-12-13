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
    const value = (node.id.typeAnnotation ?? null) === null && node.init !== null && node.init.type !== 'TSSatisfiesExpression' ? Nodes.unwrap(node.init) : undefined;
    return value !== undefined && (value.type === 'ArrayExpression' || value.type === 'ObjectExpression' || (value.type === 'NewExpression' && value.callee.type === 'Identifier' && value.callee.name === 'Set') || (value.type === 'CallExpression' && Members.is(sourceCode, value.callee, { Schema: SIMPLE_SCHEMAS })));
};

const findSingleUse = (sourceCode: SourceCode, node: ESTree.Node, { kind, isStrict, skipHotPath = false }: { readonly kind: 'expression' | 'type' | 'value'; readonly isStrict: boolean; readonly skipHotPath?: boolean }) => {
    const [variable] = sourceCode.getDeclaredVariables(node);
    const [read, ...rest] = variable === undefined ? [] : Scopes.reads(variable);
    const eligible = variable?.defs.length === 1 && read !== undefined && rest.length === 0 && !Nodes.contains(node, read) && read.parent?.type.startsWith('Export') !== true && !Exports.memberValues(sourceCode).has(read);
    const isTestTable = eligible && isStrict && Nodes.closest(read, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && TABLE_RUNNERS.has(Nodes.key(ancestor.callee) ?? '') && ancestor.arguments.some((argument) => Nodes.contains(argument, read))) !== undefined;
    const isHotPathSkipped =
        eligible && skipHotPath && (Nodes.closest(read, (ancestor): ancestor is ESTree.TSTypeQuery => ancestor.type === 'TSTypeQuery') !== undefined || Nodes.closest(read, Nodes.isCallable) !== undefined || Nodes.closest(read, (ancestor): ancestor is ESTree.Node => LOOPS.has(ancestor.type)) !== undefined);
    return eligible && !isTestTable && !isHotPathSkipped ? [{ node: variable.identifiers[0] ?? node, name: variable.name, kind }] : [];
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
        const emit = (findings: readonly { readonly node: ESTree.Node; readonly name: string; readonly kind: 'expression' | 'type' | 'value' }[]) => findings.forEach(({ node, name, kind }) => context.report({ node, messageId: 'singleUse', data: { name, kind } }));
        return {
            FunctionDeclaration: (node) => emit(isPlainFunction(node) ? findSingleUse(sourceCode, node, { kind: 'expression', isStrict }) : []),
            'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator) => {
                const isTopLevel = node.parent.parent?.type === 'Program';
                const plainValue = isTopLevel && isPlainValue(node.init);
                const plainFindings = plainValue ? findSingleUse(sourceCode, node, { kind: 'value', isStrict }) : [];
                const configFindings = !plainValue && isTopLevel && isStrict && isConfigValue(sourceCode, node) ? findSingleUse(sourceCode, node, { kind: 'value', isStrict, skipHotPath: true }) : [];
                emit([...(isPlainFunction(node.init) ? findSingleUse(sourceCode, node, { kind: 'expression', isStrict }) : []), ...plainFindings, ...configFindings]);
            },
            'Program > TSTypeAliasDeclaration': (node: ESTree.TSTypeAliasDeclaration) => emit(isStrict || (node.typeParameters ?? null) === null ? findSingleUse(sourceCode, node, { kind: 'type', isStrict }) : []),
            'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration) => emit((node.typeParameters ?? null) === null && !Nodes.has(sourceCode, node.body, { matches: ({ type }) => type === 'TSThisType' }) ? findSingleUse(sourceCode, node, { kind: 'type', isStrict }) : []),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noSingleUseDeclaration };
