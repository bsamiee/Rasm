import { defineRule, type ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCATIONS = new Set(['dirname', 'filename']);
const FILE_SCHEME = /^file:\/*$/u;
const PATTERN = /[*{}]|:\/\//u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const joined = (use: ESTree.Node): readonly ESTree.Node[] => {
    const { parent } = use;
    const call = parent?.parent?.parent;
    const isTemplate = parent?.type === 'TemplateLiteral' && parent.quasis.find(({ range }) => range[0] >= use.range[1])?.value.raw.startsWith('/') === true && !parent.quasis.some(({ value }) => PATTERN.test(value.raw));
    const isConcatenated = parent?.type === 'BinaryExpression' && parent.operator === '+' && parent.left === use && parent.right.type === 'Literal' && `${parent.right.value}`.startsWith('/');
    const isJoined = parent?.type === 'ArrayExpression' && call?.type === 'CallExpression' && Nodes.key(parent.parent) === 'join' && Nodes.isLiteral(call.arguments[0], '/');
    return [...(parent !== null && (isTemplate || isConcatenated) ? [parent] : []), ...(isJoined ? [call] : [])];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noJoinedPath = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report file paths and URLs built from text', recommended: 'recommended' },
        messages: {
            url: 'A file URL built from text leaves reserved characters unescaped, call `pathToFileURL` or `fileURLToPath`, or `toFileUrl` and `fromFileUrl` of `Path.Path`',
            path: 'A path joined with `/` text ignores the host separator, call `join` of `node:path` or `Path.Path`',
        },
    },
    create: (context) => ({
        MetaProperty: ({ parent }) => {
            const uses = parent.parent?.type === 'VariableDeclarator' ? Scopes.reads(Scopes.declared(context.sourceCode, parent.parent.id)) : [parent];
            (LOCATIONS.has(Nodes.key(parent) ?? '') ? uses : []).flatMap(joined).forEach((node) => context.report({ node, messageId: 'path' }));
        },
        TemplateLiteral: (node) => {
            if (node.expressions.length > 0 && FILE_SCHEME.test(node.quasis[0]?.value.raw ?? '')) {
                context.report({ node, messageId: 'url' });
            }
        },
        BinaryExpression: (node) => {
            if (node.operator === '+' && node.left.type === 'Literal' && FILE_SCHEME.test(`${node.left.value}`)) {
                context.report({ node, messageId: 'url' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noJoinedPath };
