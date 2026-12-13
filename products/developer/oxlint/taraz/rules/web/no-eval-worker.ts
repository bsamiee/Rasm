import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [OPERATIONS] ----------------------------------------------------------------------

const addressPrefix = (sourceCode: SourceCode, input: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): string | undefined => {
    const node = Scopes.origin(sourceCode, input);
    const value = node?.type === 'TemplateLiteral' ? node.quasis[0]?.value.cooked : Scopes.value(sourceCode, node)?.value;
    const concatenation = node?.type === 'BinaryExpression' && node.operator === '+' && !seen.has(node) ? node : undefined;
    const prefix = typeof value === 'string' ? value : undefined;
    return prefix ?? (concatenation === undefined ? undefined : addressPrefix(sourceCode, concatenation.left, new Set([...seen, concatenation])));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noEvalWorker = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report a worker built from source text',
    messages: {
        evaluated: 'Move inline worker code to a typed module and pass its URL',
    },
    check: {
        NewExpression: (node, { sourceCode }) => {
            const [source, options] = node.arguments;
            const constructor = Scopes.origin(sourceCode, node.callee) ?? node.callee;
            const imported = Scopes.builtin(sourceCode, constructor);
            const thread = imported?.name === 'Worker' && imported.source === 'worker_threads';
            const worker = thread || Scopes.isGlobal(sourceCode, constructor, 'Worker') || Scopes.isGlobal(sourceCode, constructor, 'SharedWorker');
            const address = worker ? Scopes.origin(sourceCode, source) : undefined;
            const input = Scopes.origin(sourceCode, Scopes.urlInput(sourceCode, address)?.[0] ?? address);
            const url = addressPrefix(sourceCode, input);
            const blob = input?.type === 'CallExpression' && input.callee.type === 'MemberExpression' && Nodes.key(input.callee) === 'createObjectURL' && Scopes.isUrl(sourceCode, input.callee.object) ? Scopes.origin(sourceCode, input.arguments[0]) : undefined;
            const parts = blob?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, blob.callee, 'Blob') ? Scopes.origin(sourceCode, blob.arguments[0]) : undefined;
            const inline = parts?.type === 'ArrayExpression' && parts.elements.some((part) => Scopes.origin(sourceCode, part)?.type === 'TemplateLiteral' || typeof Scopes.value(sourceCode, part)?.value === 'string');
            const evaluates = thread && Boolean(Scopes.value(sourceCode, Scopes.property(sourceCode, options, 'eval'))?.value);
            return inline || (typeof url === 'string' && URL.parse(url)?.protocol === 'data:') || evaluates ? [{ node, messageId: 'evaluated' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEvalWorker };
