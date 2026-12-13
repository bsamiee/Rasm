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
                const deferred = sync ? Nodes.returned(Nodes.property(value, 'try') ?? value) : undefined;
                const returned = direct ? value : deferred;
                const use = returned === undefined ? undefined : Nodes.unwrap(returned);
                const origin = use === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, use) ?? use);
                const api = origin?.type === 'CallExpression' ? Scopes.imported(sourceCode, origin.callee) : undefined;
                const opens = origin?.type === 'NewExpression' || (api !== undefined && OPEN.get(api.source.replace(/^node:/u, ''))?.has(api.name) === true);
                return use !== undefined && (direct || origin !== use) && opens ? [{ node: use, messageId: 'eager' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEagerAcquire };
