import type { ESTree } from '@oxlint/plugins';
import { Nodes, type Site } from '#/ast/nodes';
import { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const EVENT_TARGETS = ['document', 'navigation', 'process', 'visualViewport'];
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WORKERS]

const opening = (program: Program, input: Site): string =>
    Nodes.acyclic('', (given, again) => {
        const node = program.origin(given);
        const value = node?.type === 'TemplateLiteral' ? node.quasis[0]?.value.cooked : program.value(node)?.value;
        return typeof value === 'string' ? value : again(node?.type === 'BinaryExpression' && node.operator === '+' ? node.left : undefined);
    })(input);

// --- [LISTENERS]

const processes = (program: Program, statement: ESTree.Node): readonly ESTree.Node[] => {
    const declaration = Nodes.as(statement, 'ImportDeclaration');
    const isProcess = declaration !== undefined && declaration.importKind !== 'type' && /^(?:node:)?process$/v.test(declaration.source.value);
    return (isProcess ? declaration.specifiers : []).flatMap((specifier) => {
        const isDefault = specifier.type === 'ImportDefaultSpecifier' || (specifier.type === 'ImportSpecifier' && specifier.importKind !== 'type' && Nodes.name(specifier.imported) === 'default');
        const reads = program.reads(specifier.local);
        const defaults = reads.map((read) => Nodes.access(read)).flatMap(({ member, name }) => (member !== undefined && name === 'default' && specifier.type === 'ImportNamespaceSpecifier' ? [member] : []));
        return isDefault ? reads : defaults;
    });
};

const flagged = (program: Program, options: Site, name: string): boolean | undefined => {
    const known = program.option(options, name);
    return known && Boolean(known.value);
};

const isAborted = (program: Program, signal: Site): boolean => {
    const origin = program.origin(signal);
    const controller = program.origin(Nodes.key(origin) === 'signal' ? Nodes.as(origin, 'MemberExpression')?.object : undefined);
    const owner = program.variable(Nodes.owner(controller, 'VariableDeclarator', 'init')?.id);
    const isOwned =
        owner !== undefined &&
        (Program.isModuleLevel(owner) ||
            program.reads(owner).some((read) => {
                const { member, name, call } = Nodes.access(read);
                return member === undefined || (name === 'abort' && call !== undefined);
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
    const direct = program.callable(origin) ?? origin;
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
    'no-composed-eval': {
        type: 'problem',
        description: 'Report text run as code that is put together where it runs',
        messages: { composed: 'This text is put together where it runs, so a value in it can become code. Run constant text and pass values as arguments, or take the whole text as a parameter', timer: 'A string given to `{{name}}` runs as code. Pass a function' },
        check: {
            Program: (_, program) => {
                const isConstant = (text: Site): boolean => {
                    const origin = program.origin(text);
                    return typeof program.value(origin)?.value === 'string' || (origin?.type === 'BinaryExpression' && origin.operator === '+' && [origin.left, origin.right].every(isConstant));
                };
                const isWhole = (text: Site): boolean => {
                    const origin = program.origin(text);
                    return isConstant(origin) || (program.parameter(origin) !== undefined && program.isFixed(origin));
                };
                const run = (name: string) =>
                    program
                        .globals(new Set([name]))
                        .flatMap(({ node }) => program.uses(node))
                        .map((use) => (Nodes.owner(use, 'SequenceExpression', 'expressions')?.expressions.at(-1) === use ? use.parent : use))
                        .flatMap((callee) => Nodes.call(callee) ?? Nodes.owner(callee, 'NewExpression', 'callee') ?? []);
                const composed = ['eval', 'Function'].flatMap(run).map((node) => node.arguments.some((text) => !isWhole(text)) && { node, messageId: 'composed' as const });
                const timers = ['setInterval', 'setTimeout'].flatMap((name) => run(name).map((node) => typeof program.value(node.arguments[0])?.value === 'string' && { node, messageId: 'timer' as const, data: { name } }));
                return [composed, timers];
            },
        },
    },
    'no-eval-worker': {
        type: 'problem',
        description: 'Report a worker built from source text',
        messages: { evaluated: 'Move inline worker code to a typed module and pass its URL' },
        check: {
            NewExpression: (node, program) => {
                const [source, options] = node.arguments;
                const { source: module, name } = program.builtin(node.callee) ?? {};
                const isThread = module === 'worker_threads' && name === 'Worker';
                const isWorker = isThread || program.isGlobal(program.origin(node.callee), 'Worker', 'SharedWorker');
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
                const targets = [...program.globals(new Set(EVENT_TARGETS)), ...body.flatMap((statement) => processes(program, statement)).map((node) => ({ node, name: 'process' }))];
                const called = [
                    ...program.globals(new Set(DOM.keys())).map(({ node }) => [node, 'globalThis'] as const),
                    ...targets.flatMap(({ node, name }) =>
                        program
                            .uses(node)
                            .flatMap((use) => Nodes.access(use).member ?? [])
                            .map((member) => [member, name] as const),
                    ),
                ];
                const [removals, additions] = Map.groupBy(
                    called.flatMap(([callee, target]) => operation(program, callee, target)),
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
