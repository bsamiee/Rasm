import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPEN = new Map<string, ReadonlySet<string>>([
    ['fs', new Set(['openSync', 'opendirSync', 'watch'])],
    ['fs/promises', new Set(['open', 'opendir'])],
    ['child_process', new Set(['exec', 'execFile', 'fork', 'spawn'])],
    ['net', new Set(['connect', 'createConnection'])],
    ['tls', new Set(['connect'])],
    ['dgram', new Set(['createSocket'])],
]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const opened = (sourceCode: SourceCode, node: ESTree.Node): boolean => {
    const operation = node.type === 'CallExpression' ? Scopes.imported(sourceCode, node.callee) : undefined;
    return node.type === 'NewExpression' || (operation !== undefined && OPEN.get(operation.source.replace(/^node:/u, ''))?.has(operation.name) === true);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noEagerAcquire = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report creation of a scoped resource before its acquisition Effect runs',
    messages: {
        eager: 'This resource is created before acquisition runs. Create it inside the scoped acquisition with `Effect.sync`, `Effect.try`, or `Effect.tryPromise`.',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['acquireDisposable', 'acquireRelease', 'acquireUseRelease'] }).flatMap((member) => {
                const argument = Nodes.call(member)?.arguments[0];
                const bound = argument === undefined ? undefined : Nodes.unwrap(argument);
                const acquire = bound === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, bound) ?? bound);
                const value = acquire?.type === 'CallExpression' ? acquire.arguments[0] : undefined;
                const direct = acquire?.type === 'CallExpression' && Members.is(sourceCode, acquire.callee, { Effect: ['succeed'] });
                const sync = acquire?.type === 'CallExpression' && Members.is(sourceCode, acquire.callee, { Effect: ['sync', 'try'] });
                const returned = direct ? value : sync ? Nodes.returned(value) : undefined;
                const use = returned === undefined ? undefined : Nodes.unwrap(returned);
                const origin = use === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, use) ?? use);
                return use !== undefined && origin !== undefined && (direct || origin !== use) && opened(sourceCode, origin) ? [{ node: use, messageId: 'eager' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEagerAcquire };
