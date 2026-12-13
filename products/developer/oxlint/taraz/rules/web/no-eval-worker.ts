import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WORKERS = new Set(['SharedWorker', 'Worker']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noEvalWorker = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a worker built from source text',
    messages: {
        evaluated: 'Worker source held in a string is never checked or bundled, pass the worker module as a URL',
    },
    check: {
        NewExpression: (node, { sourceCode }) => {
            const [source, options] = node.arguments;
            const evaluated = Nodes.property(options, 'eval');
            const url = Scopes.value(sourceCode, source)?.value;
            const isBlob = source?.type === 'CallExpression' && source.callee.type === 'MemberExpression' && Nodes.key(source.callee) === 'createObjectURL';
            const isEvaluated = (evaluated !== undefined && Scopes.value(sourceCode, evaluated)?.value !== false) || isBlob || (typeof url === 'string' && url.startsWith('data:'));
            const name = node.callee.type === 'Identifier' ? node.callee.name : Nodes.key(node.callee);
            return WORKERS.has(name ?? '') && isEvaluated ? [{ node, messageId: 'evaluated' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEvalWorker };
