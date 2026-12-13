import { Rule } from '#/rule';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noErasedLiteral = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Preserve the inferred fields of a local literal',
    messages: { erased: 'Remove the broad annotation. Let the literal supply its keys and use satisfies to check a required contract' },
    check: {
        VariableDeclarator: (node) => {
            const type = node.id.typeAnnotation?.typeAnnotation;
            return node.parent.type === 'VariableDeclaration' && node.parent.kind === 'const' && (type?.type === 'TSUnknownKeyword' || type?.type === 'TSObjectKeyword') && (node.init?.type === 'ObjectExpression' || node.init?.type === 'ArrayExpression') ? [{ node: type, messageId: 'erased' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noErasedLiteral };
