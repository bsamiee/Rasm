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
    ['process', 'process'],
]);
const DOM = new Set(['addEventListener', 'removeEventListener']);
const EMITTER = new Set(['on', 'addListener', 'prependListener', 'off', 'removeListener']);
const REMOVE = new Set(['off', 'removeListener', 'removeEventListener']);
const HOSTS = new Set([...TARGETS.keys(), ...DOM]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const accesses = (sourceCode: SourceCode, receiver: ESTree.Node, target: string): readonly (readonly [callee: ESTree.Node, target: string])[] => {
    const { parent } = receiver;
    const member = parent?.type === 'MemberExpression' && parent.object === receiver ? parent : undefined;
    const nested = target === 'globalThis' ? TARGETS.get(Nodes.key(member) ?? '') : undefined;
    const aliases =
        parent?.type === 'VariableDeclarator' && parent.init === receiver && parent.id.type === 'Identifier' && parent.parent.type === 'VariableDeclaration' && parent.parent.kind === 'const'
            ? sourceCode.getDeclaredVariables(parent).flatMap((binding) => Scopes.reads(binding).flatMap((read) => accesses(sourceCode, read, target)))
            : [];
    const direct = member === undefined ? aliases : [[member, target] as const];
    return member === undefined || nested === undefined ? direct : accesses(sourceCode, member, nested);
};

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
                    ? sourceCode
                          .getDeclaredVariables(statement)
                          .filter((binding) => Scopes.definition(binding)?.node.type === 'ImportDefaultSpecifier')
                          .flatMap((binding) => Scopes.reads(binding).flatMap((read) => accesses(sourceCode, read, 'process')))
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
                const unmatched = !add && (handler.type === 'ObjectExpression' || (target === 'process' && Nodes.isCallable(handler)));
                const attached =
                    !canDetach &&
                    add &&
                    Nodes.closest(call, Nodes.isCallable) !== undefined &&
                    !(removals.get(target) ?? []).some(
                        (removal) => (removal.event === undefined || event === undefined || removal.event === event) && (removal.capture === undefined || capture === undefined || removal.capture === capture) && (removal.identity === undefined || identity === undefined || removal.identity === identity),
                    );
                return [unmatched ? [{ node: handler, messageId: 'unmatched' }] : [], attached ? [{ node: call, messageId: 'attached', data: { target } }] : []];
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUndetachedListener };
