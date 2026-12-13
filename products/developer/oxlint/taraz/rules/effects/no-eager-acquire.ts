import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OPEN = new Map([
    ['fs', ['open', 'openSync', 'opendir', 'opendirSync', 'watch']],
    ['fs/promises', ['open', 'opendir']],
    ['child_process', ['exec', 'execFile', 'fork', 'spawn']],
    ['net', ['connect', 'createConnection']],
    ['tls', ['connect']],
    ['dgram', ['createSocket']],
    ['worker_threads', ['BroadcastChannel', 'MessageChannel', 'Worker']],
]);
const HOSTS = ['AudioContext', 'BroadcastChannel', 'EventSource', 'MessageChannel', 'RTCPeerConnection', 'SharedWorker', 'WebSocket', 'WebTransport', 'Worker'];

// --- [COMPOSITION] ---------------------------------------------------------------------

const noEagerAcquire = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report creation of a scoped resource before its acquisition Effect runs',
    messages: {
        eager: 'Acquisition starts after this resource opens. Open it with `Effect.sync`, `Effect.try`, or `Effect.tryPromise` inside acquisition.',
    },
    check: {
        Program: (_, { sourceCode }) =>
            Members.uses(sourceCode, { Effect: ['acquireDisposable', 'acquireRelease', 'acquireUseRelease'] }).flatMap((member) => {
                const acquire = Scopes.origin(sourceCode, Nodes.call(member)?.arguments[0]);
                const callee = Nodes.head(acquire);
                const argument = acquire?.type === 'CallExpression' ? acquire.arguments[0] : undefined;
                const immediate = Members.is(sourceCode, callee, { Effect: ['succeed'] });
                const callback = Members.is(sourceCode, callee, { Effect: ['promise', 'sync', 'try', 'tryPromise'] }) ? Scopes.origin(sourceCode, Scopes.property(sourceCode, argument, 'try') ?? argument) : undefined;
                const value = immediate ? argument : Nodes.returned(callback);
                const origin = Scopes.origin(sourceCode, value);
                const constructor = origin?.type === 'NewExpression';
                const resource = constructor || origin?.type === 'CallExpression' ? Scopes.origin(sourceCode, origin.callee) : undefined;
                const imported = resource === undefined ? undefined : Scopes.imported(sourceCode, resource);
                const opens =
                    (imported !== undefined && OPEN.get(imported.source.replace(/^node:/u, ''))?.includes(imported.name) === true) || (constructor && resource !== undefined && (HOSTS.some((name) => Scopes.isGlobal(sourceCode, resource, name)) || Members.is(sourceCode, member, { Effect: ['acquireDisposable'] })));
                return value !== undefined && (immediate || (callback !== undefined && origin !== undefined && !Nodes.contains(callback, origin))) && opens ? [{ node: value, messageId: 'eager' }] : [];
            }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noEagerAcquire };
