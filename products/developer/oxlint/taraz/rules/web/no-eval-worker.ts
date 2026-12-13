import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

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
            const constructor = Scopes.origin(sourceCode, node.callee) ?? node.callee;
            const imported = Scopes.imported(sourceCode, constructor);
            const thread = imported?.name === 'Worker' && (imported.source === 'node:worker_threads' || imported.source === 'worker_threads');
            const worker = thread || Scopes.isGlobal(sourceCode, constructor, 'Worker') || Scopes.isGlobal(sourceCode, constructor, 'SharedWorker');
            const address = worker ? Scopes.origin(sourceCode, source) : undefined;
            const url = Scopes.value(sourceCode, address?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, address.callee, 'URL') ? address.arguments[0] : address)?.value;
            const blob = address?.type === 'CallExpression' && address.callee.type === 'MemberExpression' && Nodes.key(address.callee) === 'createObjectURL' && Scopes.isGlobal(sourceCode, address.callee.object, 'URL');
            return blob || (typeof url === 'string' && URL.parse(url)?.protocol === 'data:') || (thread && Scopes.value(sourceCode, Scopes.property(sourceCode, options, 'eval'))?.value === true) ? [{ node, messageId: 'evaluated' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEvalWorker };
