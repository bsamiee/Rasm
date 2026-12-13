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

const accesses = (sourceCode: SourceCode, receiver: ESTree.Node, target: string): readonly (readonly [callee: ESTree.Node, target: string])[] =>
    Scopes.uses(sourceCode, receiver).flatMap((read) => {
        const member = read.parent?.type === 'MemberExpression' && read.parent.object === read ? read.parent : undefined;
        const nested = target === 'globalThis' ? TARGETS.get(Nodes.key(member) ?? '') : undefined;
        const direct = member === undefined ? [] : [[member, target] as const];
        return member !== undefined && nested !== undefined ? accesses(sourceCode, member, nested) : direct;
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUndetachedListener = Rule.make(import.meta.url, {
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUndetachedListener };
