import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ACQUIRE = { Effect: ['acquireDisposable', 'acquireRelease', 'acquireUseRelease'] };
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
const CONSTRUCTORS = { Effect: ['cached'], Cache: ['make', 'makeWith'] };
const ROOTS = { ManagedRuntime: ['make'], Layer: ['launch'] };
const PROVIDERS = { Layer: ['effect', 'sync', 'succeed'], Effect: ['provideService', 'provideServiceEffect'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const resources = Rule.family(import.meta.url, {
    'no-eager-acquire': {
        type: 'problem',
        description: 'Report creation of a scoped resource before its acquisition Effect runs',
        messages: {
            escape: 'This resource opens before the Effect runs and has no release here. Acquire it lazily in its owning scope',
            eager: 'Acquisition starts after this resource opens. Open it with `Effect.sync`, `Effect.try`, or `Effect.tryPromise` inside acquisition.',
        },
        members: [
            [
                { Effect: [...ACQUIRE.Effect, 'succeed'] },
                (member, { sourceCode }) => {
                    const direct = Members.isCore(sourceCode, member, { Effect: ['succeed'] });
                    const call = Nodes.call(member);
                    const acquire = direct ? call : Scopes.origin(sourceCode, call?.arguments[0]);
                    const callee = Nodes.head(acquire);
                    const argument = acquire?.type === 'CallExpression' ? acquire.arguments[0] : undefined;
                    const immediate = Members.is(sourceCode, callee, { Effect: ['succeed'] });
                    const callback = Members.is(sourceCode, callee, { Effect: ['promise', 'sync', 'try', 'tryPromise'] }) ? Scopes.origin(sourceCode, Scopes.property(sourceCode, argument, 'try') ?? argument) : undefined;
                    const value = immediate ? argument : Nodes.returned(callback);
                    const origin = Scopes.origin(sourceCode, value);
                    const constructor = origin?.type === 'NewExpression';
                    const resource = constructor || origin?.type === 'CallExpression' ? Scopes.origin(sourceCode, origin.callee) : undefined;
                    const imported = Scopes.builtin(sourceCode, resource);
                    const opens = (imported !== undefined && OPEN.get(imported.source)?.includes(imported.name) === true) || (constructor && resource !== undefined && (HOSTS.some((name) => Scopes.isGlobal(sourceCode, resource, name)) || Members.is(sourceCode, member, { Effect: ['acquireDisposable'] })));
                    const standalone = direct && call !== undefined && value === origin && !Scopes.uses(sourceCode, call).some(({ parent }) => parent?.type === 'CallExpression' && Members.isCore(sourceCode, parent.callee, ACQUIRE));
                    const eager = direct ? standalone : immediate || (callback !== undefined && origin !== undefined && !Nodes.contains(callback, origin));
                    return value !== undefined && eager && opens ? [{ node: value, messageId: direct ? 'escape' : 'eager' }] : [];
                },
            ],
        ],
    },
    'no-single-read-cache': {
        type: 'suggestion',
        description: 'Report a newly created cache that has one immediate read and cannot serve another request',
        messages: { single: 'This cache is created and read once in the same execution. Run the lookup directly, or acquire the cache where repeated reads can share it' },
        members: [
            [
                CONSTRUCTORS,
                (named, { sourceCode }) => {
                    const built = Nodes.call(named) ?? named;
                    const isCachedEffect = Members.is(sourceCode, named, { Effect: ['cached'] });
                    const next = Pipes.next(sourceCode, built);
                    const result = Pipes.result(sourceCode, built);
                    const declaration = result.parent?.type === 'YieldExpression' ? result.parent.parent : null;
                    const variable = declaration?.type === 'VariableDeclarator' && declaration.id.type === 'Identifier' && declaration.parent.type === 'VariableDeclaration' && declaration.parent.kind === 'const' ? sourceCode.getDeclaredVariables(declaration)[0] : undefined;
                    const reads = variable?.references.filter((reference) => reference.isRead()) ?? [];
                    const use = reads.length === 1 ? reads[0]?.identifier : undefined;
                    const get = use === undefined || isCachedEffect ? undefined : Pipes.next(sourceCode, use);
                    const lookedUp = get !== undefined && Members.is(sourceCode, get.callee, { Cache: ['get'] }) ? Pipes.result(sourceCode, get.node) : undefined;
                    const execution = isCachedEffect ? use : lookedUp;
                    const inBlock = declaration === null ? undefined : Nodes.closest(declaration, Nodes.is('BlockStatement'));
                    const statement = execution?.parent?.type === 'YieldExpression' ? execution.parent.parent : undefined;
                    const once = inBlock !== undefined && (((statement?.type === 'ReturnStatement' || statement?.type === 'ExpressionStatement') && statement.parent === inBlock) || (statement?.type === 'VariableDeclarator' && statement.parent.parent === inBlock));
                    return once || (isCachedEffect && Members.is(sourceCode, next?.callee, { Effect: ['flatten'] })) ? [{ node: built, messageId: 'single' }] : [];
                },
            ],
        ],
    },
    'prefer-service-layer': {
        type: 'suggestion',
        description: 'Keep construction of a service with its owning layer',
        messages: { alias: 'This test layer returns the live layer. Use the live layer explicitly or supply an independent test implementation', layer: 'Export the layer from the module owning {{name}} and provide it at the composition root' },
        check: {
            PropertyDefinition: (node, { sourceCode }) => {
                const owner = node.parent.type === 'ClassBody' && node.static && /^(?:layer)?(?:Test|Mock|Stub|Fake)$/u.test(Nodes.key(node) ?? '') ? node.parent.parent : undefined;
                const value = node.value?.type === 'ArrowFunctionExpression' && node.value.params.length === 0 ? Nodes.returned(node.value) : node.value;
                const target = value?.type === 'MemberExpression' ? value.object : undefined;
                const live = Nodes.key(value);
                const same = target?.type === 'ThisExpression' || (target?.type === 'Identifier' && Scopes.definition(Scopes.resolve(sourceCode, target))?.node === owner);
                const entry = Nodes.isClass(owner) && same && (live === 'Live' || live === 'layer') ? owner.body.body.find((field) => field.type === 'PropertyDefinition' && field.static && Nodes.key(field) === live) : undefined;
                const source = entry?.type === 'PropertyDefinition' ? Scopes.origin(sourceCode, entry.value) : undefined;
                const stages = Pipes.steps(sourceCode, source);
                const constructs = Members.isCore(sourceCode, Nodes.head(stages[0] ?? source), { Layer: ['effect', 'effectContext', 'effectDiscard', 'empty', 'fresh', 'merge', 'mergeAll', 'mock', 'provide', 'provideMerge', 'succeed', 'succeedContext', 'suspend', 'sync', 'syncContext', 'unwrap'] });
                const annotated =
                    entry?.type === 'PropertyDefinition' &&
                    [node, entry].some(({ typeAnnotation }) => {
                        const type = typeAnnotation?.typeAnnotation;
                        return type?.type === 'TSTypeReference' && Members.isCore(sourceCode, type.typeName, { Layer: ['Layer'] });
                    });
                return annotated || (constructs && stages.slice(1).every((step) => Members.isCore(sourceCode, Nodes.head(step), { Layer: ['provide', 'provideMerge', 'merge', 'fresh', 'orDie'] }))) ? [{ node, messageId: 'alias' }] : [];
            },
            Program: (_, { sourceCode, filename }) =>
                /\.(?:test|spec)\.[cm]?[jt]sx?$/u.test(filename)
                    ? []
                    : Members.uses(sourceCode, PROVIDERS)
                          .filter((member) => Members.isCore(sourceCode, member, PROVIDERS))
                          .flatMap((member) => {
                              const boundary = Nodes.closest(member, (site): site is typeof site => Nodes.isCallable(site) || (site.type === 'CallExpression' && Members.isCore(sourceCode, site.callee, ROOTS)));
                              const program = boundary?.parent;
                              const assembled = program?.type === 'CallExpression' && Members.isCore(sourceCode, program.callee, { Effect: ['gen'] }) ? Pipes.next(sourceCode, program) : undefined;
                              const unwrapped = assembled !== undefined && Members.isCore(sourceCode, assembled.callee, { Layer: ['unwrap'] }) ? assembled.node : undefined;
                              const root = boundary?.type === 'CallExpression' || (unwrapped !== undefined && Members.isCore(sourceCode, Pipes.next(sourceCode, unwrapped)?.callee, ROOTS));
                              const call = Nodes.call(member);
                              const value = call?.arguments.length === 1 ? Nodes.call(call)?.arguments[0] : call?.arguments.at(-1);
                              const lazy = Members.of(sourceCode, member)?.name === 'sync';
                              const factory = value?.type === 'CallExpression' ? value.callee : undefined;
                              const constructor = lazy ? value : factory;
                              const specifier = constructor?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, constructor))?.node : undefined;
                              const imported = specifier?.type === 'ImportSpecifier' ? specifier : undefined;
                              const name = imported === undefined ? undefined : Exports.name(imported.imported);
                              return !root && constructor !== undefined && imported?.parent.type === 'ImportDeclaration' && name !== undefined && /^make[A-Z]/u.test(name) && /^(?:\.\.?|#)\//u.test(imported.parent.source.value) ? [{ node: constructor, messageId: 'layer', data: { name } }] : [];
                          }),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { resources };
