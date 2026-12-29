import type { ESTree } from '@oxlint/plugins';
import globals from 'globals';
import { Lifecycle } from '#/ast/lifecycle';
import { Node } from '#/ast/node';
import type { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const RERUN = ['head', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
const RENDER = new Set(['parts', 'view']);
const FORMATTERS = new Set(Object.getOwnPropertyNames(Intl).filter((name) => /^[A-Z]/v.test(name) && name !== Intl.Locale.name));
const CALLABLE = new Set([Intl.Collator.name, Intl.DateTimeFormat.name, Intl.NumberFormat.name]);
const AMBIENT = new Map([
    ['Date', new Set(['now'])],
    ['Math', new Set(['random'])],
    ['Temporal', new Set(['Now'])],
    ['crypto', new Set(['getRandomValues', 'randomUUID'])],
    ['performance', new Set(['now'])],
]);
const CONNECTIONS = new Set(['WebSocket', 'EventSource', 'XMLHttpRequest']);
const CALLS = new Set(['Date', 'fetch', 'setTimeout', 'setInterval', 'clearTimeout', 'clearInterval', 'addEventListener', 'removeEventListener']);
const BROWSER = new Set(Object.keys(globals.browser))
    .difference(new Set(Object.keys(globals['shared-node-browser'])))
    .union(new Set(['localStorage', 'navigator', 'sessionStorage', 'window']))
    .difference(new Set(['self', ...AMBIENT.keys(), ...CONNECTIONS, ...CALLS]));
const GLOBALS = new Set([...AMBIENT.keys(), ...CONNECTIONS, ...CALLS]);
const RUNNERS = { Effect: /^run(?:Callback|Fork|(?:Promise|Sync)(?:Exit)?)(?:With)?$/v } satisfies Selector;
const DEFINERS = { Component: ['lazy'], Html: ['customElement'], Mount: ['make', 'makeStream'] } satisfies Selector;

// --- [OPERATIONS] ----------------------------------------------------------------------

const isValue = ({ parent }: ESTree.Node): boolean => parent?.type.startsWith('TS') !== true || Node.isWrapper(parent);

const effectRuns = (program: Program): readonly ESTree.Node[] => {
    const runtimeRuns = program
        .members({ ManagedRuntime: ['make'] })
        .flatMap((member) => program.accesses(Node.call(member) ?? member))
        .flatMap(({ node, name }) => (RUNNERS.Effect.test(name) && Node.call(node) !== undefined ? [node] : []));
    const direct = program
        .members(RUNNERS)
        .flatMap((member) => (program.member(member)?.name.endsWith('With') === true ? program.uses(member).flatMap((use) => Node.call(use) ?? []) : [member]))
        .flatMap((runner) => program.uses(runner))
        .filter((use) => Node.call(use) !== undefined || program.steps(use.parent).indexOf(use) > 0);
    return [...direct, ...runtimeRuns];
};

const isFreshKey = (program: Program, key: Node, lifecycle: Lifecycle): boolean => {
    const origin = program.origin(key);
    const locale = Node.as(Node.as(origin, 'NewExpression')?.callee, 'MemberExpression');
    const isLocale = Node.key(locale) === Intl.Locale.name && program.isGlobal(locale?.object, 'Intl');
    return origin !== undefined && (isLocale || Node.is('ArrayExpression', 'ArrowFunctionExpression', 'FunctionExpression', 'ObjectExpression')(origin)) && (origin === key || lifecycle.evaluates(origin));
};

const allocates = (program: Program, lifecycle: Lifecycle, node: ESTree.Node): boolean =>
    lifecycle.evaluates(node, (owner) => {
        const outerCall = Node.argument(owner, 0);
        const memo = program.is(outerCall?.callee, { Function: ['memoize', 'memoizeIdempotent'] }) ? outerCall : undefined;
        const lookup = Node.argument(owner, 1);
        const map = Node.receiver(lookup, 'getOrInsertComputed');
        const cache = Node.as(program.origin(map), 'NewExpression');
        const isLocal = cache?.arguments.length === 0 && lifecycle.evaluates(cache) && program.reads(map).length <= 1;
        const misses = program.isGlobal(cache?.callee, 'Map', 'WeakMap') && (isLocal || isFreshKey(program, lookup?.arguments[0], lifecycle));
        const isReusable = memo !== undefined && !lifecycle.evaluates(memo);
        return [...lifecycle.calls(memo ?? owner).filter((site) => !isReusable || isFreshKey(program, site.arguments[0], lifecycle)), ...(misses ? [lookup] : [])];
    });

const ambientReads = (program: Program, { node, name }: ReturnType<Program['accesses']>[number]): readonly ESTree.Node[] =>
    program.uses(node).flatMap((read) => {
        const member = Node.owner(read, 'MemberExpression', 'object');
        const creation = Node.owner(read, 'NewExpression', 'callee');
        const methods = AMBIENT.get(name)?.has(Node.key(member) ?? '') === true && member !== undefined ? program.uses(member).map((use) => (name === 'Temporal' ? Node.owner(use, 'MemberExpression', 'object') : use)) : [];
        const isRead = creation !== undefined && (CONNECTIONS.has(name) || (name === 'Date' && creation.arguments.length === 0));
        return [...[...(CALLS.has(name) ? [read] : []), ...methods].flatMap((use) => Node.call(use)?.callee ?? []), ...(isRead ? [read] : [])];
    });

const tables = (program: Program, options: unknown): readonly { readonly node: ESTree.Node; readonly name: string; readonly table: ESTree.Node | undefined }[] => {
    const modules = typeof options === 'object' && options !== null && 'tables' in options && typeof options.tables === 'object' && options.tables !== null ? new Map<string, unknown>(Object.entries(options.tables)) : new Map<string, unknown>();
    const configuredReads = program.source.ast.body.flatMap((statement) => {
        const names = statement.type === 'ImportDeclaration' ? modules.get(statement.source.value) : undefined;
        return statement.type === 'ImportDeclaration' && Array.isArray(names) ? statement.specifiers.filter((specifier) => specifier.type === 'ImportSpecifier' && names.includes(Node.name(specifier.imported))).flatMap(({ local }) => program.reads(local)) : [];
    });
    return [...program.members({ HtmlKeyboard: ['shortcuts'] }), ...configuredReads].flatMap((callee) => {
        const node = Node.invocation(callee);
        return node === undefined ? [] : [{ node, name: program.source.getText(callee), table: node.arguments[0] }];
    });
};

const isConstant = (program: Program, table: ESTree.Node, { value }: Lifecycle): boolean => !program.references(table).some(({ resolved }) => resolved?.identifiers.some((identifier) => Node.contains(value, identifier) && !Node.contains(table, identifier)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const components = defineRules(import.meta.url, {
    'no-render-intl-allocation': {
        type: 'problem',
        description: 'Report an Intl formatter constructed during render',
        messages: { allocated: '`{{name}}` constructs an Intl formatter during `{{callback}}`, reuse a formatter or cache it by a stable key' },
        check: {
            Program: (_, program) => {
                const lifecycles = Lifecycle.of(program, RERUN);
                return (lifecycles.length === 0 ? [] : program.globals(new Set(['Intl'])))
                    .flatMap(({ node }) => program.accesses(node))
                    .filter(({ name }) => FORMATTERS.has(name))
                    .flatMap(({ node, name }) => program.uses(node).flatMap((use) => Node.owner(use, 'NewExpression', 'callee') ?? (CALLABLE.has(name) ? Node.call(use) : undefined) ?? []))
                    .flatMap((node) => lifecycles.map((lifecycle) => allocates(program, lifecycle, node) && { node, messageId: 'allocated' as const, data: { name: program.source.getText(node.callee), callback: lifecycle.callback } }));
            },
        },
    },
    'no-impure-ui-callback': {
        type: 'problem',
        description: 'Report browser reads, effect runs, and component definitions inside UI lifecycle callbacks',
        messages: {
            global: '`{{name}}` reads the browser inside `{{callback}}`, which also runs on the server and in tests, move it to `Mount.make`, `HtmlCommand`, or `HtmlSubscription`',
            ambient: '`{{name}}` reads time, randomness, or network data inside `{{callback}}`, supply that value through props, model, or a Command result',
            definition: '`{{name}}` defines a new component on each render and loses its state, declare it at module scope',
            factory: '`{{name}}` defines a component inside a runtime closure, declare it at module scope and pass dependencies through props or context',
            run: '`{{name}}` runs an effect inside `{{callback}}`, return a `Command`, a `Subscription`, or a message',
            table: '`{{name}}` builds a constant table inside `{{callback}}` on every render, declare it outside render',
        },
        schema: [{ type: 'object', properties: { tables: { type: 'object', additionalProperties: { type: 'array', items: { type: 'string' } } } }, additionalProperties: false }],
        defaultOptions: [{ tables: {} }],
        check: {
            Program: (_, program, { options: [option] }) => {
                const lifecycles = Lifecycle.of(program, ['init', ...RERUN]);
                const definitions = Lifecycle.definitions(program).map(({ callee }) => callee);
                const findCallees = (selector: Parameters<Program['members']>[0]) => program.members(selector).filter((member) => Node.call(member) !== undefined);
                const [browser = [], hosted = []] = lifecycles.length === 0 ? [] : [BROWSER, GLOBALS].map((names) => program.globals(names).filter(({ node }) => isValue(node)));
                const reads = { global: browser.map(({ node }) => node), ambient: hosted.flatMap((access) => ambientReads(program, access)), definition: [...definitions, ...findCallees(DEFINERS)], run: effectRuns(program) };
                const callbackReads = (['global', 'ambient', 'definition', 'run'] as const).flatMap((messageId) => reads[messageId].map((node) => lifecycles.map((lifecycle) => lifecycle.evaluates(node) && { node, messageId, data: { name: program.source.getText(node), callback: lifecycle.callback } })));
                const factories = definitions.map((node) => {
                    const closure = lifecycles.some(({ value }) => Node.contains(value, node)) ? undefined : Node.closest(node, Node.isCallable);
                    return closure !== undefined && (closure.typeParameters ?? null) === null && { node, messageId: 'factory' as const, data: { name: program.source.getText(node) } };
                });
                const tableFindings = tables(program, option).map(
                    ({ node, name, table }) =>
                        ((table?.type === 'ArrayExpression' && table.elements.length > 0) || (table?.type === 'ObjectExpression' && table.properties.length > 0)) &&
                        !program.isSuspended(table) &&
                        lifecycles.map((lifecycle) => RENDER.has(lifecycle.callback) && lifecycle.evaluates(node) && isConstant(program, table, lifecycle) && { node, messageId: 'table' as const, data: { name, callback: lifecycle.callback } }),
                );
                return [callbackReads, factories, tableFindings];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { components };
