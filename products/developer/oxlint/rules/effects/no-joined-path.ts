import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCATIONS = new Set(['dirname', 'filename']);
const FILE_SCHEME = /^file:\/*$/u;
const PATTERN = /[*{}]|:\/\//u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const text = (sourceCode: SourceCode, node: ESTree.Node | undefined): string => {
    const value = Scopes.value(sourceCode, node)?.value;
    return typeof value === 'string' ? value : '';
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noJoinedPath = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report file paths and URLs built from text',
    messages: {
        url: 'A file URL built from text leaves reserved characters unescaped, call `pathToFileURL` or `fileURLToPath`, or `toFileUrl` and `fromFileUrl` of `Path.Path`',
        path: 'A path joined with `/` text ignores the host separator, call `join` of `node:path` or `Path.Path`',
    },
    check: {
        MetaProperty: ({ parent }, { sourceCode }) => {
            const declarator = parent.parent?.type === 'VariableDeclarator' && parent.parent.init === parent ? parent.parent : undefined;
            const uses = declarator === undefined ? [parent] : Scopes.reads(Scopes.declared(sourceCode, declarator.id));
            return (LOCATIONS.has(Nodes.key(parent) ?? '') ? uses : [])
                .flatMap((use) => {
                    const { parent: holder } = use;
                    const call = holder?.parent?.parent;
                    const isTemplate = holder?.type === 'TemplateLiteral' && holder.quasis.find(({ range }) => range[0] >= use.range[1])?.value.raw.startsWith('/') === true && !holder.quasis.some(({ value }) => PATTERN.test(value.raw));
                    const isConcatenated = holder?.type === 'BinaryExpression' && holder.operator === '+' && holder.left === use && text(sourceCode, holder.right).startsWith('/');
                    const isJoined = holder?.type === 'ArrayExpression' && call?.type === 'CallExpression' && Nodes.key(holder.parent) === 'join' && text(sourceCode, call.arguments[0]) === '/';
                    return [...(holder !== null && (isTemplate || isConcatenated) ? [holder] : []), ...(isJoined ? [call] : [])];
                })
                .map((node) => ({ node, messageId: 'path' }));
        },
        TemplateLiteral: (node) => (node.expressions.length > 0 && FILE_SCHEME.test(node.quasis[0]?.value.raw ?? '') ? [{ node, messageId: 'url' }] : []),
        BinaryExpression: (node, { sourceCode }) => (node.operator === '+' && FILE_SCHEME.test(text(sourceCode, node.left)) ? [{ node, messageId: 'url' }] : []),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noJoinedPath };
