import { defineRule, type ESTree } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [OPERATIONS] ----------------------------------------------------------------------

const joined = (use: ESTree.Node): ESTree.Node | undefined => {
    const { parent } = use;
    if (parent?.type === 'TemplateLiteral') {
        const isSeparated = parent.quasis.find(({ range }) => range[0] >= use.range[1])?.value.raw.startsWith('/') === true;
        return isSeparated && !parent.quasis.some(({ value }) => /[*{}]|:\/\//u.test(value.raw)) ? parent : undefined;
    }
    if (parent?.type === 'BinaryExpression' && parent.operator === '+') {
        return parent.left === use && parent.right.type === 'Literal' && `${parent.right.value}`.startsWith('/') ? parent : undefined;
    }
    const call = parent?.parent?.parent;
    return parent?.type === 'ArrayExpression' && call?.type === 'CallExpression' && Nodes.key(parent.parent) === 'join' && Nodes.isLiteral(call.arguments[0], '/') ? call : undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noJoinedPath = defineRule({
    meta: {
        type: 'problem',
        messages: {
            url: 'A file URL built from text leaves reserved characters unescaped, call `pathToFileURL` or `fileURLToPath`, or `toFileUrl` and `fromFileUrl` of `Path.Path`',
            path: 'A path joined with `/` text ignores the host separator, call `join` of `node:path` or `Path.Path`',
        },
    },
    create: (context) => ({
        MetaProperty: ({ parent }) => {
            const uses = parent.parent?.type === 'VariableDeclarator' ? Scopes.reads(Scopes.declared(context.sourceCode, parent.parent.id)) : [parent];
            uses.map(joined)
                .filter((node) => node !== undefined)
                .filter(() => /^(?:dirname|filename)$/u.test(Nodes.key(parent) ?? ''))
                .forEach((node) => context.report({ node, messageId: 'path' }));
        },
        TemplateLiteral: (node) => {
            if (node.expressions.length > 0 && /^file:\/*$/u.test(node.quasis[0]?.value.raw ?? '')) {
                context.report({ node, messageId: 'url' });
            }
        },
        BinaryExpression: (node) => {
            if (node.operator === '+' && node.left.type === 'Literal' && /^file:\/*$/u.test(`${node.left.value}`)) {
                context.report({ node, messageId: 'url' });
            }
        },
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noJoinedPath };
