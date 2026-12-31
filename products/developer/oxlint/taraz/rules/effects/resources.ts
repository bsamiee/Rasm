import type { ESTree } from '@oxlint/plugins';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const ACQUIRE = { Effect: ['acquireDisposable', 'acquireRelease', 'acquireUseRelease'] } satisfies Selector;
const HOSTS = ['AudioContext', 'BroadcastChannel', 'EventSource', 'MessageChannel', 'RTCPeerConnection', 'SharedWorker', 'WebSocket', 'WebSocketStream', 'WebTransport', 'Worker'];

const OPEN = new Map([
    ['child_process', ['exec', 'execFile', 'fork', 'spawn']],
    ['dgram', ['createSocket']],
    ['fs', ['open', 'openSync', 'opendir', 'opendirSync', 'watch']],
    ['fs/promises', ['open', 'opendir']],
    ['http2', ['connect']],
    ['net', ['connect', 'createConnection']],
    ['sqlite', ['Database', 'DatabaseSync']],
    ['tls', ['connect']],
    ['worker_threads', ['BroadcastChannel', 'MessageChannel', 'Worker']],
]);

const ROOTS = { ManagedRuntime: ['make'], Layer: ['launch'] } satisfies Selector;
const COMPOSES = ['provide', 'provideMerge', 'merge', 'fresh', 'orDie'] as const;
const LAYERS = { Layer: ['effect', 'effectContext', 'effectDiscard', 'empty', 'fresh', 'merge', 'mergeAll', 'mock', 'provide', 'provideMerge', 'succeed', 'succeedContext', 'suspend', 'sync', 'syncContext', 'unwrap'] } satisfies Selector;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIFETIMES]

const opens = (program: Program, origin: Node, isDisposable: boolean): boolean => {
    const creation = Node.as(origin, 'NewExpression', 'CallExpression');
    const resource = program.origin(creation?.callee);
    const { source = '', name = '' } = program.builtin(resource) ?? {};
    const isHost = creation?.type === 'NewExpression' && resource !== undefined && (isDisposable || program.isGlobal(resource, ...HOSTS));
    return OPEN.get(source)?.includes(name) === true || isHost;
};

const isLastRead = (use: Node): boolean => {
    const step = Node.owner(use, 'YieldExpression', 'argument');
    const holder = Node.owner(step, 'VariableDeclarator', 'init')?.parent ?? Node.as(step?.parent, 'ReturnStatement', 'ExpressionStatement');
    return holder?.parent?.type === 'BlockStatement' && Node.closest(holder, Node.is('BlockStatement')) === holder.parent;
};

// --- [LAYERS]

const isLayer = (program: Program, value: Node): boolean => {
    const source = program.origin(value);
    const [first = source, ...steps] = program.steps(source);
    return program.is(Node.head(first), LAYERS) && steps.every((step) => program.is(Node.head(step), { Layer: COMPOSES }));
};

const isRoot = (program: Program, member: ESTree.Node): boolean => {
    const boundary = Node.closest(member, (site): site is typeof site => Node.isCallable(site) || (site.type === 'CallExpression' && program.is(site.callee, ROOTS)));
    const generator = Node.owner(boundary, 'CallExpression', 'arguments');
    const unwrapStep = generator !== undefined && program.is(generator.callee, { Effect: ['gen'] }) ? program.next(generator) : undefined;
    const rootStep = unwrapStep !== undefined && program.is(unwrapStep.callee, { Layer: ['unwrap'] }) ? program.next(unwrapStep.node) : undefined;
    return boundary?.type === 'CallExpression' || program.is(rootStep?.callee, ROOTS);
};

const importedName = (program: Program, node: Node): string | undefined => {
    const { type, node: specifier } = (node?.type === 'Identifier' ? program.definition(node) : undefined) ?? {};
    return type === 'ImportBinding' && specifier?.type === 'ImportSpecifier' && program.member(node) === undefined ? Node.name(specifier.imported) : undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const resources = defineRules(import.meta.url, {
    'no-eager-acquire': {
        type: 'problem',
        description: 'Report creation of a scoped resource before its acquisition Effect runs',
        messages: { escape: 'This resource opens before the Effect runs and has no release here. Acquire it lazily in its owning scope', eager: { suggest: 'Acquisition starts after this resource opens. Open it with `Effect.sync`, `Effect.try`, or `Effect.tryPromise` inside acquisition.' } },
        uses: { Effect: [...ACQUIRE.Effect, 'succeed'] },
        member: (member, program) => {
            const call = Node.call(member);
            const isDirect = program.is(member, { Effect: ['succeed'] });
            const acquire = isDirect ? call : program.origin(call?.arguments[0]);
            const callee = Node.head(acquire);
            const argument = Node.as(acquire, 'CallExpression')?.arguments[0];
            const isHeld = program.is(callee, { Effect: ['succeed'] });
            const callback = program.is(callee, { Effect: ['promise', 'sync', 'try', 'tryPromise'] }) ? program.origin(program.property(argument, 'try') ?? argument) : undefined;
            const value = isHeld ? argument : Node.returnValue(callback);
            const origin = program.origin(value);
            const isOutside = callback !== undefined && origin !== undefined && !Node.contains(callback, origin);
            const isEscaping = call !== undefined && value === origin && !program.uses(call).some((use) => program.is(Node.owner(use, 'CallExpression', 'arguments')?.callee, ACQUIRE));
            return (
                value !== undefined &&
                (isDirect ? isEscaping : isHeld || isOutside) &&
                opens(program, origin, program.is(member, { Effect: ['acquireDisposable'] })) && { node: value, messageId: isDirect ? 'escape' : 'eager', to: value === origin ? Template.rewrite(program, acquire, { 'Effect.succeed($resource)': 'Effect.sync(() => $resource)' }) : undefined }
            );
        },
    },
    'no-single-read-cache': {
        type: 'suggestion',
        description: 'Report a newly created cache that has one immediate read and cannot serve another request',
        messages: { single: { fix: 'This cache is created and read once in the same execution. Run the lookup directly, or acquire the cache where repeated reads can share it' } },
        uses: { Effect: ['cached'], Cache: ['make', 'makeWith'] },
        member: (member, program) => {
            const node = Node.call(member) ?? member;
            const isEffect = program.is(member, { Effect: ['cached'] });
            const next = program.next(node);
            const step = Node.owner(program.result(node), 'YieldExpression', 'argument');
            const [read, ...others] = program.reads(program.binding(step));
            const get = read === undefined || isEffect ? undefined : program.next(read);
            const lookup = get !== undefined && program.is(get.callee, { Cache: ['get'] }) ? program.result(get.node) : undefined;
            const use = isEffect ? read : lookup;
            const block = step && Node.closest(step, Node.is('BlockStatement'));
            const isOnce = others.length === 0 && block !== undefined && isLastRead(use) && use !== undefined && Node.closest(use, Node.is('BlockStatement')) === block;
            return (isOnce || (isEffect && program.is(next?.callee, { Effect: ['flatten'] }))) && { node, messageId: 'single', to: Template.rewrite(program, next?.node, { 'Effect.flatten(Effect.cached($effect))': '$effect' }) };
        },
    },
    'prefer-service-layer': {
        type: 'suggestion',
        description: 'Keep construction of a service with its owning layer',
        messages: { alias: 'This layer returns `{{live}}` unchanged. Read `{{live}}` itself or supply an independent implementation', layer: 'Export the layer from the module owning {{name}} and provide it at the composition root' },
        check: {
            PropertyDefinition: (node, program) => {
                const owner = node.static ? node.parent.parent : undefined;
                const value = Node.as(node.value?.type === 'ArrowFunctionExpression' && node.value.params.length === 0 ? Node.returnValue(node.value) : node.value, 'MemberExpression');
                const live = Node.key(value) ?? '';
                const isOwn = value?.object.type === 'ThisExpression' || (value?.object.type === 'Identifier' && program.definition(value.object)?.node === owner);
                const entry = Node.isClass(owner) && isOwn ? owner.body.body.find((field) => field.type === 'PropertyDefinition' && field.static && field !== node && Node.key(field) === live) : undefined;
                const isAnnotated = entry !== undefined && [node, entry].some((field) => program.is(Node.as(Node.annotation(field), 'TSTypeReference')?.typeName, { Layer: ['Layer'] }));
                return entry?.type === 'PropertyDefinition' && (isAnnotated || isLayer(program, entry.value)) && { node, messageId: 'alias', data: { live } };
            },
        },
        uses: { Layer: ['effect', 'sync', 'succeed'], Effect: ['provideService', 'provideServiceEffect'] },
        member: (member, program, { filename }) => {
            const call = Node.call(member);
            const value = call?.arguments.length === 1 ? Node.call(call)?.arguments[0] : call?.arguments.at(-1);
            const constructor = program.is(member, { Layer: ['sync'] }) ? value : Node.as(value, 'CallExpression')?.callee;
            const factory = importedName(program, constructor) ?? '';
            const declaration = program.definition(constructor)?.node.parent;
            const isSibling = declaration?.type === 'ImportDeclaration' && /^(?:\.\.?|#)\//v.test(declaration.source.value);
            const isMade = /^make[A-Z]/v.test(factory) && isSibling && !/\.(?:spec|test)\.[cm]?[jt]sx?$/v.test(filename) && !isRoot(program, member);
            return isMade && constructor !== undefined && { node: constructor, messageId: 'layer', data: { name: factory } };
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { resources };
