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

const findSingleUse = (sourceCode: SourceCode, node: ESTree.Node, { kind, skipHotPath = false }: { readonly kind: 'expression' | 'steps' | 'type' | 'value'; readonly skipHotPath?: boolean }) => {
    const [variable] = sourceCode.getDeclaredVariables(node);
    const [read, ...rest] = variable === undefined ? [] : Scopes.reads(variable);
    const eligible = variable?.defs.length === 1 && read !== undefined && rest.length === 0 && !Nodes.contains(node, read) && read.parent?.type.startsWith('Export') !== true && !Exports.memberValues(sourceCode).has(read);
    const isTestTable = eligible && Nodes.closest(read, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && TABLE_RUNNERS.has(Nodes.key(ancestor.callee) ?? '') && ancestor.arguments.some((argument) => Nodes.contains(argument, read))) !== undefined;
    const isHotPathSkipped =
        eligible && skipHotPath && (Nodes.closest(read, (ancestor): ancestor is ESTree.TSTypeQuery => ancestor.type === 'TSTypeQuery') !== undefined || Nodes.closest(read, Nodes.isCallable) !== undefined || Nodes.closest(read, (ancestor): ancestor is ESTree.Node => LOOPS.has(ancestor.type)) !== undefined);
    return eligible && !isTestTable && !isHotPathSkipped ? [{ node: variable.identifiers[0] ?? node, name: variable.name, kind }] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noSingleUseDeclaration = defineRule({
    meta: {
        type: 'suggestion',
        docs: { description: 'Report a module value, function, or type read once, whose body belongs at its reader', recommended: 'recommended' },
        messages: { singleUse: '`{{name}}` has one reader, write its {{kind}} there' },
    },
    create: (context) => {
        const { sourceCode } = context;
        const emit = (findings: readonly { readonly node: ESTree.Node; readonly name: string; readonly kind: 'expression' | 'steps' | 'type' | 'value' }[]) => findings.forEach(({ node, name, kind }) => context.report({ node, messageId: 'singleUse', data: { name, kind } }));
        const callable = (node: ESTree.Node, held: ESTree.Node | null) => (Nodes.isCallable(held) ? findSingleUse(sourceCode, node, { kind: Nodes.returned(held) === undefined || held.generator ? 'steps' : 'expression' }) : []);
        return {
            FunctionDeclaration: (node) => emit(callable(node, node)),
            'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator) => {
                const isTopLevel = node.parent.parent?.type === 'Program';
                const value = node.init === null ? undefined : Nodes.unwrap(node.init);
                const isPlain = (value?.type === 'Literal' && !('regex' in value) && typeof value.value !== 'number') || (value?.type === 'TemplateLiteral' && value.expressions.length === 0);
                const isConfig =
                    (node.id.typeAnnotation ?? null) === null &&
                    node.init?.type !== 'TSSatisfiesExpression' &&
                    (value?.type === 'ArrayExpression' || value?.type === 'ObjectExpression' || (value?.type === 'NewExpression' && value.callee.type === 'Identifier' && value.callee.name === 'Set') || (value?.type === 'CallExpression' && Members.is(sourceCode, value.callee, { Schema: SIMPLE_SCHEMAS })));
                const plainFindings = isTopLevel && isPlain ? findSingleUse(sourceCode, node, { kind: 'value' }) : [];
                const configFindings = isTopLevel && !isPlain && isConfig ? findSingleUse(sourceCode, node, { kind: 'value', skipHotPath: true }) : [];
                emit([...callable(node, node.init), ...plainFindings, ...configFindings]);
            },
            'Program > TSTypeAliasDeclaration': (node: ESTree.TSTypeAliasDeclaration) => emit(findSingleUse(sourceCode, node, { kind: 'type' })),
            'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration) => emit((node.typeParameters ?? null) === null && !Nodes.has(sourceCode, node.body, { matches: ({ type }) => type === 'TSThisType' }) ? findSingleUse(sourceCode, node, { kind: 'type' }) : []),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noSingleUseDeclaration };
