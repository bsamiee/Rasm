import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const TARGETS = new Map([
    ['window', 'globalThis'],
    ['self', 'globalThis'],
    ['globalThis', 'globalThis'],
    ['document', 'document'],
    ['navigation', 'navigation'],
    ['process', 'process'],
    ['visualViewport', 'visualViewport'],
]);
const DOM = new Set(['addEventListener', 'removeEventListener']);
const EMITTER = new Set(['on', 'addListener', 'prependListener', 'off', 'removeListener']);
const REMOVE = new Set(['off', 'removeListener', 'removeEventListener']);
const HOSTS = new Set([...TARGETS.keys(), ...DOM]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const addressPrefix = (sourceCode: SourceCode, input: ESTree.Node | undefined, seen: ReadonlySet<ESTree.Node> = new Set()): string | undefined => {
    const node = Scopes.origin(sourceCode, input);
    const value = node?.type === 'TemplateLiteral' ? node.quasis[0]?.value.cooked : Scopes.value(sourceCode, node)?.value;
    const concatenation = node?.type === 'BinaryExpression' && node.operator === '+' && !seen.has(node) ? node : undefined;
    const prefix = typeof value === 'string' ? value : undefined;
    return prefix ?? (concatenation === undefined ? undefined : addressPrefix(sourceCode, concatenation.left, new Set([...seen, concatenation])));
};
const accesses = (sourceCode: SourceCode, receiver: ESTree.Node, target: string): readonly (readonly [callee: ESTree.Node, target: string])[] =>
    Scopes.uses(sourceCode, receiver).flatMap((read) => {
        const member = read.parent?.type === 'MemberExpression' && read.parent.object === read ? read.parent : undefined;
        const nested = target === 'globalThis' ? TARGETS.get(Nodes.key(member) ?? '') : undefined;
        const direct = member === undefined ? [] : [[member, target] as const];
        return member !== undefined && nested !== undefined ? accesses(sourceCode, member, nested) : direct;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosts = Rule.family(import.meta.url, {
    'no-eval-worker': {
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
    },
    'no-undetached-listener': {
        type: 'problem',
        description: 'Report listeners on global hosts with no matching cleanup',
        messages: {
            attached: 'Remove the listener from `{{target}}` with the same event and listener, and match the capture option when present',
            unmatched: 'A newly allocated listener cannot remove the registered listener, pass the registered listener',
        },
        check: {
            Program: (program, { sourceCode }) => {
                const native = Scopes.globals(sourceCode, HOSTS).flatMap((root) => {
                    const target = root.type === 'Identifier' ? TARGETS.get(root.name) : undefined;
                    return target === undefined ? [[root, 'globalThis'] as const] : accesses(sourceCode, root, target);
                });
                const imported = program.body.flatMap((statement) =>
                    statement.type === 'ImportDeclaration' && statement.importKind !== 'type' && (statement.source.value === 'node:process' || statement.source.value === 'process')
                        ? sourceCode.getDeclaredVariables(statement).flatMap((binding) => {
                              const specifier = Scopes.definition(binding)?.node;
                              return Scopes.reads(binding).flatMap((read) => {
                                  const member = read.parent;
                                  const namespaceDefault = specifier?.type === 'ImportNamespaceSpecifier' && member?.type === 'MemberExpression' && member.object === read && Nodes.key(member) === 'default' ? member : undefined;
                                  const explicitDefault = specifier?.type === 'ImportSpecifier' && specifier.importKind !== 'type' && (specifier.imported.type === 'Identifier' ? specifier.imported.name : specifier.imported.value) === 'default';
                                  const receiver = specifier?.type === 'ImportDefaultSpecifier' || explicitDefault ? read : namespaceDefault;
                                  return receiver === undefined ? [] : accesses(sourceCode, receiver, 'process');
                              });
                          })
                        : [],
                );
                const operations = [...native, ...imported]
                    .flatMap(([callee, target]) => {
                        const emitter = target === 'process';
                        const name = callee.type === 'Identifier' ? callee.name : Nodes.key(callee);
                        const call = Nodes.call(callee);
                        const [event, handler, options] = call?.arguments ?? [];
                        const empty = Scopes.value(sourceCode, handler);
                        return name === undefined || !(emitter ? EMITTER : DOM).has(name) || call === undefined || event === undefined || handler === undefined || call.arguments.some((part) => part.type === 'SpreadElement') || (!emitter && empty !== undefined && (empty.value === undefined || empty.value === null))
                            ? []
                            : [{ add: !REMOVE.has(name), call, target, event, handler: Nodes.unwrap(handler), options: emitter ? undefined : options }];
                    })
                    .map(({ event, handler, options, ...operation }) => {
                        const origin = Scopes.origin(sourceCode, handler);
                        const binding = origin === undefined ? undefined : Scopes.resolve(sourceCode, origin);
                        const definition = Scopes.definition(binding)?.node;
                        const direct = Nodes.isCallable(definition) ? definition : origin;
                        const stable = binding?.references.some((reference) => !reference.init && reference.isWrite()) !== true;
                        const named = stable && direct?.type === 'Identifier' ? (binding ?? direct.name) : undefined;
                        const primitive = Scopes.value(sourceCode, options);
                        const object = operation.add && options !== undefined && primitive === undefined ? options : undefined;
                        const signal = Scopes.property(sourceCode, object, 'signal');
                        const signalNode = Scopes.origin(sourceCode, signal);
                        const controller = Scopes.origin(sourceCode, signalNode?.type === 'MemberExpression' && Nodes.key(signalNode) === 'signal' ? signalNode.object : undefined);
                        const owner = controller?.parent?.type === 'VariableDeclarator' ? sourceCode.getDeclaredVariables(controller.parent)[0] : undefined;
                        const abortable = owner !== undefined && (Scopes.isModuleLevel(owner) || Scopes.reads(owner).some((read) => read.parent?.type !== 'MemberExpression' || read.parent.object !== read || (Nodes.key(read.parent) === 'abort' && Nodes.call(read.parent) !== undefined)));
                        const orphan = controller?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, controller.callee, 'AbortController') && !abortable;
                        const flag = (name: string) => {
                            const property = Scopes.property(sourceCode, options, name);
                            const value = Scopes.value(sourceCode, property);
                            return property === null || value !== undefined ? Boolean(value?.value) : undefined;
                        };
                        return {
                            ...operation,
                            handler,
                            identity: Nodes.isCallable(direct) || direct?.type === 'ObjectExpression' ? direct : named,
                            event: Scopes.value(sourceCode, event)?.value,
                            capture: options === undefined || primitive !== undefined ? Boolean(primitive?.value) : flag('capture'),
                            canDetach: object !== undefined && (flag('once') !== false || signal === undefined || (signalNode !== undefined && !orphan && Scopes.value(sourceCode, signalNode) === undefined)),
                        };
                    });
                const removals = Map.groupBy(
                    operations.filter(({ add }) => !add),
                    ({ target }) => target,
                );
                return operations.flatMap(({ add, call, target, event, handler, identity, capture, canDetach }) => {
                    const unmatched = !add && (handler.type === 'ObjectExpression' || Nodes.isCallable(handler));
                    const registration = Nodes.closest(call, Nodes.isCallable);
                    const attached =
                        !canDetach &&
                        add &&
                        registration !== undefined &&
                        !(removals.get(target) ?? []).some(
                            (removal) =>
                                (registration.type === 'FunctionDeclaration' || removal.call.range[0] > registration.range[0] || Nodes.closest(removal.call, Nodes.isCallable) !== undefined) &&
                                (removal.event === undefined || event === undefined || removal.event === event) &&
                                (removal.capture === undefined || capture === undefined || removal.capture === capture) &&
                                (removal.identity === undefined || identity === undefined || removal.identity === identity),
                        );
                    return [unmatched ? [{ node: handler, messageId: 'unmatched' }] : [], attached ? [{ node: call, messageId: 'attached', data: { target } }] : []];
                });
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hosts };
