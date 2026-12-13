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
const DOM = new Map([
    ['addEventListener', true],
    ['removeEventListener', false],
]);
const EMITTER = new Map([
    ['on', true],
    ['addListener', true],
    ['prependListener', true],
    ['off', false],
    ['removeListener', false],
]);
const HOSTS = new Set([...TARGETS.keys(), ...DOM.keys()]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const accesses = (sourceCode: SourceCode, receiver: ESTree.Node, target: string): readonly (readonly [callee: ESTree.Node, target: string])[] => {
    const { parent } = receiver;
    const member = parent?.type === 'MemberExpression' && parent.object === receiver ? parent : undefined;
    const nested = target === 'globalThis' ? TARGETS.get(Nodes.key(member) ?? '') : undefined;
    return member !== undefined
        ? nested === undefined
            ? [[member, target]]
            : accesses(sourceCode, member, nested)
        : parent?.type === 'VariableDeclarator' && parent.init === receiver && parent.id.type === 'Identifier' && parent.parent.kind === 'const'
          ? sourceCode.getDeclaredVariables(parent).flatMap((binding) => Scopes.reads(binding).flatMap((read) => accesses(sourceCode, read, target)))
          : [];
};

const identity = (sourceCode: SourceCode, expression: ESTree.Node) => {
    const origin = Scopes.origin(sourceCode, expression);
    const binding = origin === undefined ? undefined : Scopes.resolve(sourceCode, origin);
    const declaration = Scopes.definition(binding)?.node;
    return Nodes.isCallable(declaration) ? declaration : origin?.type === 'Identifier' ? (binding?.references.some((reference) => !reference.init && reference.isWrite()) === true ? undefined : (binding ?? origin.name)) : Nodes.isCallable(origin) || origin?.type === 'ObjectExpression' ? origin : undefined;
};

const detaches = (sourceCode: SourceCode, signal: ESTree.Node | null | undefined): boolean => {
    const origin = Scopes.origin(sourceCode, signal);
    const receiver = origin?.type === 'MemberExpression' && Nodes.key(origin) === 'signal' ? Nodes.unwrap(origin.object) : undefined;
    const controller = Scopes.origin(sourceCode, receiver);
    const binding = controller?.parent?.type === 'VariableDeclarator' ? sourceCode.getDeclaredVariables(controller.parent)[0] : undefined;
    return (
        signal === undefined ||
        (origin !== undefined &&
            Scopes.value(sourceCode, origin) === undefined &&
            (controller?.type !== 'NewExpression' ||
                !Scopes.isGlobal(sourceCode, controller.callee, 'AbortController') ||
                (binding !== undefined && (Scopes.isModuleLevel(binding) || Scopes.reads(binding).some((read) => read.parent?.type !== 'MemberExpression' || read.parent.object !== read || Nodes.key(read.parent) === 'abort')))))
    );
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUndetachedListener = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report listeners on global hosts with no matching cleanup',
    messages: {
        attached: 'Give this listener on `{{target}}` an owned abort signal or remove it from the same target with the same event, listener, and capture value',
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
                          return Scopes.reads(binding).flatMap((read) =>
                              specifier?.type === 'ImportDefaultSpecifier' || Scopes.imported(sourceCode, read)?.name === 'default'
                                  ? accesses(sourceCode, read, 'process')
                                  : specifier?.type === 'ImportNamespaceSpecifier' && read.parent?.type === 'MemberExpression' && read.parent.object === read && Nodes.key(read.parent) === 'default'
                                    ? accesses(sourceCode, read.parent, 'process')
                                    : [],
                          );
                      })
                    : [],
            );
            const operations = [...native, ...imported]
                .flatMap(([callee, target]) => {
                    const emitter = target === 'process';
                    const name = callee.type === 'Identifier' ? callee.name : Nodes.key(callee);
                    const add = (emitter ? EMITTER : DOM).get(name ?? '');
                    const call = Nodes.call(callee);
                    const [event, handler, options] = call?.arguments ?? [];
                    const empty = Scopes.value(sourceCode, handler);
                    return add === undefined || call === undefined || event === undefined || handler === undefined || call.arguments.some((part) => part.type === 'SpreadElement') || (!emitter && empty !== undefined && (empty.value === undefined || empty.value === null))
                        ? []
                        : [{ add, call, target, event, handler: Nodes.unwrap(handler), options: emitter ? undefined : options }];
                })
                .map(({ event, handler, options, ...operation }) => {
                    const primitive = Scopes.value(sourceCode, options);
                    const flag = (name: string) => {
                        const property = Scopes.property(sourceCode, options, name);
                        const value = Scopes.value(sourceCode, property);
                        return property === null ? false : value === undefined ? undefined : Boolean(value.value);
                    };
                    return {
                        ...operation,
                        handler,
                        identity: identity(sourceCode, handler),
                        event: Scopes.value(sourceCode, event)?.value,
                        capture: options === undefined || primitive !== undefined ? Boolean(primitive?.value) : flag('capture'),
                        canDetach: operation.add && options !== undefined && primitive === undefined && (flag('once') !== false || detaches(sourceCode, Scopes.property(sourceCode, options, 'signal'))),
                    };
                });
            const removals = Map.groupBy(
                operations.filter(({ add }) => !add),
                ({ target }) => target,
            );
            return operations.flatMap(({ add, call, target, event, handler, identity: registered, capture, canDetach }) => {
                const unmatched = !add && (handler.type === 'ObjectExpression' || (target === 'process' && Nodes.isCallable(handler)));
                const attached =
                    !canDetach &&
                    add &&
                    Nodes.closest(call, Nodes.isCallable) !== undefined &&
                    !(removals.get(target) ?? []).some(
                        (removal) => (removal.event === undefined || event === undefined || removal.event === event) && (removal.capture === undefined || capture === undefined || removal.capture === capture) && (removal.identity === undefined || registered === undefined || removal.identity === registered),
                    );
                return unmatched ? [{ node: handler, messageId: 'unmatched' }] : attached ? [{ node: call, messageId: 'attached', data: { target } }] : [];
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUndetachedListener };
