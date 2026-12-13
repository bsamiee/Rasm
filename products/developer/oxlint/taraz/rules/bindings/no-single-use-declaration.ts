import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIMPLE_SCHEMAS = { Schema: ['Array', 'Literal', 'Literals', 'NonEmptyArray', 'NullOr', 'Option', 'UndefinedOr', 'optional', 'optionalKey'] };
const TABLE_RUNNERS = new Set(['each', 'for']);
const isLoop = Nodes.is('DoWhileStatement', 'ForInStatement', 'ForOfStatement', 'ForStatement', 'WhileStatement');
const isQuery = Nodes.is('TSTypeQuery');
const isThis = Nodes.is('TSThisType');

// --- [OPERATIONS] ----------------------------------------------------------------------

const single = (sourceCode: SourceCode, node: ESTree.Node, kind: 'expression' | 'steps' | 'type' | 'value', isHot = false) => {
    const [variable] = sourceCode.getDeclaredVariables(node);
    const [read, ...rest] = Scopes.reads(variable);
    const isEligible = variable?.defs.length === 1 && read !== undefined && rest.length === 0 && !Nodes.contains(node, read) && !Exports.has(sourceCode, node) && !Exports.memberValues(sourceCode).has(read);
    const isTable = isEligible && Nodes.closest(read, (ancestor): ancestor is ESTree.CallExpression => ancestor.type === 'CallExpression' && TABLE_RUNNERS.has(Nodes.key(ancestor.callee) ?? '') && ancestor.arguments.some((argument) => Nodes.contains(argument, read))) !== undefined;
    const isQueried = isEligible && Nodes.closest(read, isQuery) !== undefined;
    const isHotPath = isEligible && isHot && (isQueried || Nodes.closest(read, Nodes.isCallable) !== undefined || Nodes.closest(read, isLoop) !== undefined);
    const literal = node.type === 'VariableDeclarator' && (node.id.typeAnnotation ?? null) === null && (node.init?.type === 'Literal' || (node.init?.type === 'TemplateLiteral' && node.init.expressions.length === 0)) ? node : undefined;
    return isEligible && !isTable && !isHotPath
        ? [
              {
                  node: variable.identifiers[0] ?? node,
                  messageId: 'singleUse' as const,
                  data: { name: variable.name, kind },
                  suggest: kind === 'value' && !isQueried && literal !== undefined ? [{ messageId: 'inline' as const, data: { name: variable.name, kind }, fix: Rule.inline(sourceCode, literal, read) }] : [],
              },
          ]
        : [];
};

const callable = (sourceCode: SourceCode, node: ESTree.Node, held: ESTree.Node | null) => (Nodes.isCallable(held) ? single(sourceCode, node, Nodes.returned(held) === undefined || held.generator ? 'steps' : 'expression') : []);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noSingleUseDeclaration = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a module value, function, or type read once, whose body belongs at its reader',
    hasSuggestions: true,
    messages: {
        singleUse: '`{{name}}` has one reader, write its {{kind}} there',
        inline: 'Move the {{kind}} of `{{name}}` into its reader',
    },
    check: {
        FunctionDeclaration: (node, { sourceCode }) => callable(sourceCode, node, node),
        'VariableDeclaration[kind="const"] > VariableDeclarator[id.type="Identifier"]': (node: ESTree.VariableDeclarator, { sourceCode }) => {
            const value = node.init === null ? undefined : Nodes.unwrap(node.init);
            const isPlain = (value?.type === 'Literal' && !('regex' in value) && typeof value.value !== 'number') || (value?.type === 'TemplateLiteral' && value.expressions.length === 0);
            const isConfig =
                (node.id.typeAnnotation ?? null) === null &&
                node.init?.type !== 'TSSatisfiesExpression' &&
                (value?.type === 'ArrayExpression' || value?.type === 'ObjectExpression' || (value?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, value.callee, 'Set')) || (value?.type === 'CallExpression' && Members.is(sourceCode, value.callee, SIMPLE_SCHEMAS)));
            return [...callable(sourceCode, node, node.init), ...(node.parent.parent?.type === 'Program' && (isPlain || isConfig) ? single(sourceCode, node, 'value', !isPlain) : [])];
        },
        'Program > TSTypeAliasDeclaration': (node: ESTree.TSTypeAliasDeclaration, { sourceCode }) => single(sourceCode, node, 'type'),
        'Program > TSInterfaceDeclaration': (node: ESTree.TSInterfaceDeclaration, { sourceCode }) => ((node.typeParameters ?? null) === null && !Nodes.has(sourceCode, node.body, { matches: isThis }) ? single(sourceCode, node, 'type') : []),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noSingleUseDeclaration };
