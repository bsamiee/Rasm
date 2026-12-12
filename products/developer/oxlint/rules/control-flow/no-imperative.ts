import { defineRule, type ESTree } from '@oxlint/plugins';

// --- [COMPOSITION] ---------------------------------------------------------------------

const noImperative = defineRule({
    meta: {
        type: 'suggestion',
        messages: {
            binding: 'Bind with `const` from one expression, state carried across steps is a fold, `Array.mapAccum`, or a `Ref`',
            loop: 'Name the loop by the member doing it: an `Array` or `Iterator` traversal, `Array.mapAccum`, `Effect.forEach`, or a `Stream`',
            branch: 'End the `if` block with `return`, or choose the value with a ternary, `Match`, or a table read by key',
        },
    },
    create: (context) => {
        const loop = (node: ESTree.Node) => context.report({ node, messageId: 'loop' });
        return {
            VariableDeclaration: (node) => {
                if (node.kind === 'let' || node.kind === 'var') {
                    context.report({ node, messageId: 'binding' });
                }
            },
            IfStatement: ({ alternate }) => {
                if (alternate !== null) {
                    context.report({ node: alternate, messageId: 'branch' });
                }
            },
            ForStatement: loop,
            ForInStatement: loop,
            ForOfStatement: loop,
            WhileStatement: loop,
            DoWhileStatement: loop,
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noImperative };
