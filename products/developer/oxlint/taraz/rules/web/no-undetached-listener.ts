import type { ESTree, SourceCode, Variable } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DOM = new Map<string, 'add' | 'remove'>([
    ['addEventListener', 'add'],
    ['removeEventListener', 'remove'],
]);
const EMITTER = new Map<string, 'add' | 'remove'>([
    ['on', 'add'],
    ['addListener', 'add'],
    ['prependListener', 'add'],
    ['off', 'remove'],
    ['removeListener', 'remove'],
]);
const GLOBAL_TARGETS = new Map([
    ['window', 'globalThis'],
    ['self', 'globalThis'],
    ['globalThis', 'globalThis'],
    ['document', 'document'],
    ['process', 'process'],
]);
const HOSTS = new Set([...GLOBAL_TARGETS.keys(), ...DOM.keys()]);

// --- [OPERATIONS] ----------------------------------------------------------------------

const listener = (sourceCode: SourceCode, expression: ESTree.Node, before = Number.POSITIVE_INFINITY): ESTree.Node | Variable | string | undefined => {
    const node = Nodes.unwrap(expression);
    const binding = Scopes.resolve(sourceCode, node);
    const declaration = Scopes.definition(binding)?.node;
    const init = Scopes.initializer(sourceCode, node);
    const alias = init?.type === 'Identifier' && init.range[0] < before ? listener(sourceCode, init, init.range[0]) : undefined;
    const named = Nodes.isCallable(declaration) ? declaration : undefined;
    const allocated = Nodes.isCallable(init) || init?.type === 'ObjectExpression' ? init : undefined;
    const local = node.type === 'Identifier' ? (binding ?? node.name) : undefined;
    return alias ?? named ?? allocated ?? local ?? (Nodes.isCallable(node) || node.type === 'ObjectExpression' ? node : undefined);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const noUndetachedListener = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report listeners on global hosts with no matching cleanup',
    messages: {
        attached: 'Give this listener on `{{target}}` an owned abort signal or remove it from the same target with the same event, listener, and capture value',
        unmatched: 'A new function never matches the one registered, pass the registered function',
    },
    check: {
        Program: (program, { sourceCode }) => {
            const processImports = program.body.flatMap((statement) =>
                statement.type === 'ImportDeclaration' && statement.importKind !== 'type' && (statement.source.value === 'node:process' || statement.source.value === 'process')
                    ? sourceCode
                          .getDeclaredVariables(statement)
                          .filter((binding) => Scopes.definition(binding)?.node.type === 'ImportDefaultSpecifier')
                          .flatMap(Scopes.reads)
                    : [],
            );
            const imported = new Set(processImports);
            const operations = [...Scopes.globals(sourceCode, HOSTS), ...imported]
                .flatMap((root) => {
                    const base = root.type === 'Identifier' ? root.name : '';
                    const global = imported.has(root) ? 'process' : GLOBAL_TARGETS.get(base);
                    const member = root.parent?.type === 'MemberExpression' && root.parent.object === root ? root.parent : undefined;
                    const property = global === 'globalThis' ? GLOBAL_TARGETS.get(Nodes.key(member) ?? '') : undefined;
                    const receiver = property === undefined ? root : member;
                    const target = property ?? global ?? 'globalThis';
                    const method = receiver?.parent?.type === 'MemberExpression' && receiver.parent.object === receiver ? receiver.parent : undefined;
                    const call = Nodes.call(global === undefined ? root : method);
                    const action = (target === 'process' ? EMITTER : DOM).get(global === undefined ? base : (Nodes.key(method) ?? ''));
                    const [event, handler, argument] = call?.arguments ?? [];
                    const value = Scopes.value(sourceCode, handler);
                    const empty = target !== 'process' && value !== undefined && (value.value === undefined || value.value === null);
                    return call === undefined || action === undefined || event === undefined || handler === undefined || empty || call.arguments.some((part) => part.type === 'SpreadElement') ? [] : [{ call, target, action, event, handler: Nodes.unwrap(handler), argument }];
                })
                .map(({ argument, event, handler, ...operation }) => {
                    const options = argument === undefined || operation.target === 'process' ? undefined : Nodes.unwrap(argument);
                    const primitive = Scopes.value(sourceCode, options);
                    const fields = options?.type === 'ObjectExpression' ? options.properties : undefined;
                    const read = (name: string): ESTree.Node | false | undefined => {
                        const property = fields?.findLast((held) => held.type === 'SpreadElement' || (held.computed && Nodes.key(held) === undefined) || Nodes.key(held) === name);
                        const value = property?.type === 'Property' && Nodes.key(property) === name ? property.value : undefined;
                        return property === undefined ? false : value;
                    };
                    const flag = (name: string): boolean | undefined => {
                        const field = read(name);
                        const value = Scopes.value(sourceCode, field === false ? undefined : field);
                        const known = value === undefined ? undefined : Boolean(value.value);
                        return field === false ? false : known;
                    };
                    const signal = read('signal');
                    const signalNode = signal === false || signal === undefined ? undefined : Nodes.unwrap(Scopes.initializer(sourceCode, signal) ?? signal);
                    const controller = signalNode?.type === 'MemberExpression' && Nodes.key(signalNode) === 'signal' ? Nodes.unwrap(signalNode.object) : undefined;
                    const binding = controller === undefined ? undefined : Scopes.resolve(sourceCode, controller);
                    const init = controller === undefined ? undefined : (Scopes.initializer(sourceCode, controller) ?? controller);
                    const owned = init?.type === 'NewExpression' && Scopes.isGlobal(sourceCode, init.callee, 'AbortController');
                    const escapes = binding !== undefined && (Scopes.isModuleLevel(binding) || Scopes.reads(binding).some((ref) => ref.parent?.type !== 'MemberExpression' || ref.parent.object !== ref || Nodes.key(ref.parent) !== 'signal'));
                    const detaches = signal === undefined || (signalNode !== undefined && Scopes.value(sourceCode, signalNode) === undefined && (!owned || escapes));
                    const converted = primitive === undefined && options !== undefined ? undefined : Boolean(primitive?.value);
                    return {
                        ...operation,
                        handler,
                        identity: listener(sourceCode, handler),
                        event: Scopes.value(sourceCode, event)?.value,
                        capture: fields === undefined ? converted : flag('capture'),
                        canDetach: fields === undefined ? options !== undefined && primitive === undefined : flag('once') !== false || detaches,
                    };
                });
            const removals = Map.groupBy(
                operations.filter(({ action }) => action === 'remove'),
                ({ target }) => target,
            );
            return operations.flatMap(({ action, call, target, event, handler, identity, capture, canDetach }) => {
                const unmatched = action === 'remove' && target === 'process' && Nodes.isCallable(handler);
                const attached =
                    action === 'add' &&
                    !canDetach &&
                    Nodes.closest(call, Nodes.isCallable) !== undefined &&
                    !(removals.get(target) ?? []).some(
                        (removal) => (event === undefined || removal.event === undefined || removal.event === event) && (capture === undefined || removal.capture === undefined || removal.capture === capture) && (identity === undefined || removal.identity === undefined || removal.identity === identity),
                    );
                return [...(unmatched ? [{ node: handler, messageId: 'unmatched' as const }] : []), ...(attached ? [{ node: call, messageId: 'attached' as const, data: { target } }] : [])];
            });
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noUndetachedListener };
