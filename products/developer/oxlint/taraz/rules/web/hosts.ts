import type { ESTree } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const TARGETS = new Map([
    ['window', 'globalThis'],
    ['self', 'globalThis'],
    ['globalThis', 'globalThis'],
    ['document', 'document'],
    ['navigation', 'navigation'],
    ['process', 'process'],
    ['visualViewport', 'visualViewport'],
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

// --- [WORKERS]

const opening = (program: Program, input: Site, seen: ReadonlySet<ESTree.Node> = new Set()): string => {
    const node = program.origin(input);
    const value = node?.type === 'TemplateLiteral' ? node.quasis[0]?.value.cooked : program.value(node)?.value;
    const sum = node?.type === 'BinaryExpression' && node.operator === '+' && !seen.has(node) ? node : undefined;
    const left = sum === undefined ? '' : opening(program, sum.left, new Set([...seen, sum]));
    return typeof value === 'string' ? value : left;
};

// --- [LISTENERS]

const accesses = (program: Program, receiver: ESTree.Node, target: string): readonly (readonly [callee: ESTree.Node, target: string])[] =>
    program.uses(receiver).flatMap((read) => {
        const member = Nodes.owner(read, 'MemberExpression', 'object');
        const nested = target === 'globalThis' ? TARGETS.get(Nodes.key(member) ?? '') : undefined;
        const direct = member === undefined ? [] : [[member, target] as const];
        return member === undefined || nested === undefined ? direct : accesses(program, member, nested);
    });

const processes = (program: Program, statement: ESTree.Node): readonly ESTree.Node[] => {
    const declaration = Nodes.as(statement, 'ImportDeclaration');
    const isProcess = declaration !== undefined && declaration.importKind !== 'type' && /^(?:node:)?process$/v.test(declaration.source.value);
    return (isProcess ? declaration.specifiers : []).flatMap((specifier) => {
        const isDefault = specifier.type === 'ImportDefaultSpecifier' || (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && Nodes.name(specifier.imported) === 'default');
        const reads = program.reads(specifier.local);
        const members = specifier.type === 'ImportNamespaceSpecifier' ? reads.flatMap((read) => Nodes.owner(read, 'MemberExpression', 'object') ?? []) : [];
        return isDefault ? reads : members.filter((member) => Nodes.key(member) === 'default');
    });
};

const flagged = (program: Program, options: Site, name: string): boolean | undefined => {
    const property = program.property(options, name);
    const known = program.value(property);
    return property === null || known !== undefined ? Boolean(known?.value) : undefined;
};

const isAborted = (program: Program, signal: Site): boolean => {
    const origin = program.origin(signal);
    const controller = program.origin(Nodes.key(origin) === 'signal' ? Nodes.as(origin, 'MemberExpression')?.object : undefined);
    const owner = program.variable(Nodes.owner(controller, 'VariableDeclarator', 'init')?.id);
    const isOwned =
        owner !== undefined &&
        (Program.isModuleLevel(owner) ||
            program.reads(owner).some((read) => {
                const member = Nodes.owner(read, 'MemberExpression', 'object');
                return member === undefined || (Nodes.key(member) === 'abort' && Nodes.call(member) !== undefined);
            }));
    const isOrphan = program.isGlobal(Nodes.as(controller, 'NewExpression')?.callee, 'AbortController') && !isOwned;
    return signal === undefined || (origin !== undefined && !isOrphan && program.value(origin) === undefined);
};

const operation = (program: Program, callee: ESTree.Node, target: string) => {
    const isEmitter = target === 'process';
    const call = Nodes.call(callee);
    const [event, given, options] = call?.arguments ?? [];
    const isAdded = (isEmitter ? EMITTER : DOM).get(callee.type === 'Identifier' ? callee.name : (Nodes.key(callee) ?? ''));
    const known = program.value(given);
    const isEmpty = !isEmitter && known !== undefined && (known.value === undefined || known.value === null);

    const handler = given && Nodes.unwrap(given);
    const origin = program.origin(handler);
    const definition = program.definition(origin)?.node;
    const direct = Nodes.isCallable(definition) ? definition : origin;
    const binding = program.variable(origin);
    const isStable = binding === undefined || program.isFixed(binding);
    const named = direct?.type === 'Identifier' && isStable ? (binding ?? direct.name) : undefined;
    const settings = isEmitter ? undefined : options;
    const flag = program.value(settings);
    const canDetach = isAdded === true && settings !== undefined && flag === undefined && (flagged(program, settings, 'once') !== false || isAborted(program, program.property(settings, 'signal')));
    return isAdded === undefined || call === undefined || event === undefined || handler === undefined || isEmpty || call.arguments.some((part) => part.type === 'SpreadElement')
        ? []
        : [{ isAdded, call, target, handler, canDetach, identity: Nodes.isCallable(direct) || direct?.type === 'ObjectExpression' ? direct : named, event: program.value(event)?.value, capture: settings === undefined || flag !== undefined ? Boolean(flag?.value) : flagged(program, settings, 'capture') }];
};

const agrees = <A>(left: A | undefined, right: A | undefined): boolean => left === undefined || right === undefined || left === right;

// --- [COMPOSITION] ---------------------------------------------------------------------

const hosts = defineRules(import.meta.url, {
    'no-eval-worker': {
        type: 'problem',
        description: 'Report a worker built from source text',
        messages: { evaluated: 'Move inline worker code to a typed module and pass its URL' },
        check: {
            NewExpression: (node, program) => {
                const [source, options] = node.arguments;
                const { source: module, name } = program.builtin(node.callee) ?? {};
                const isThread = module === 'worker_threads' && name === 'Worker';
                const isWorker = isThread || ['Worker', 'SharedWorker'].some((host) => program.isGlobal(program.origin(node.callee), host));
                const address = isWorker ? program.origin(source) : undefined;
                const input = program.origin(program.urlInput(address)?.[0] ?? address);
                const created = Nodes.receiver(input, 'createObjectURL');
                const blob = program.isUrl(created) ? Nodes.as(program.origin(Nodes.as(input, 'CallExpression')?.arguments[0]), 'NewExpression') : undefined;
                const parts = program.isGlobal(blob?.callee, 'Blob') ? Nodes.as(program.origin(blob?.arguments[0]), 'ArrayExpression')?.elements : undefined;
                const isInline = parts?.some((part) => program.origin(part)?.type === 'TemplateLiteral' || typeof program.value(part)?.value === 'string') === true;
                return (isInline || URL.parse(opening(program, input))?.protocol === 'data:' || (isThread && flagged(program, options, 'eval') === true)) && { node, messageId: 'evaluated' };
            },
        },
    },
    'no-undetached-listener': {
        type: 'problem',
        description: 'Report listeners on global hosts with no matching cleanup',
        messages: { attached: 'Remove the listener from `{{target}}` with the same event and listener, and match the capture option when present', unmatched: 'A newly allocated listener cannot remove the registered listener, pass the registered listener' },
        check: {
            Program: ({ body }, program) => {
                const native = program.globals(HOSTS).flatMap((root) => {
                    const target = TARGETS.get(Nodes.as(root, 'Identifier')?.name ?? '');
                    return target === undefined ? [[root, 'globalThis'] as const] : accesses(program, root, target);
                });
                const imported = body.flatMap((statement) => processes(program, statement)).flatMap((read) => accesses(program, read, 'process'));
                const [removals, additions] = Map.groupBy(
                    [...native, ...imported].flatMap(([callee, target]) => operation(program, callee, target)),
                    ({ isAdded }) => isAdded,
                )
                    .entries()
                    .reduce<readonly (readonly ReturnType<typeof operation>[number][])[]>((held, [isAdded, group]) => held.with(Number(isAdded), group), [[], []]);
                const isRemoved = ({ call, target, event, capture, identity }: ReturnType<typeof operation>[number], registration: ESTree.Node): boolean =>
                    removals?.some(
                        (removal) =>
                            removal.target === target &&
                            (registration.type === 'FunctionDeclaration' || removal.call.range[0] > registration.range[0] || Nodes.closest(removal.call, Nodes.isCallable) !== undefined) &&
                            removal.call !== call &&
                            agrees(removal.event, event) &&
                            agrees(removal.capture, capture) &&
                            agrees(removal.identity, identity),
                    ) === true;
                return [
                    (additions ?? []).map((added) => {
                        const registration = Nodes.closest(added.call, Nodes.isCallable);
                        return !added.canDetach && registration !== undefined && !isRemoved(added, registration) && { node: added.call, messageId: 'attached' as const, data: { target: added.target } };
                    }),
                    (removals ?? []).map(({ handler }) => (handler.type === 'ObjectExpression' || Nodes.isCallable(handler)) && { node: handler, messageId: 'unmatched' as const }),
                ];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { hosts };
