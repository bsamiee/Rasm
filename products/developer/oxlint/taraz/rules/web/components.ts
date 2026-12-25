import type { ESTree } from '@oxlint/plugins';
import { DEFINITIONS, Lifecycle } from '#/ast/lifecycle';
import { Nodes, type Site } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { defineRules } from '#/define-rules';

// --- [VALUES] --------------------------------------------------------------------------

const RERUN = ['head', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
const RENDER = new Set(['parts', 'view']);
const FORMATTERS = new Set(Object.getOwnPropertyNames(Intl).filter((name) => /^[A-Z]/v.test(name) && name !== Intl.Locale.name));
const CALLABLE = new Set([Intl.Collator.name, Intl.DateTimeFormat.name, Intl.NumberFormat.name]);
const BROWSER = new Set(['IntersectionObserver', 'MutationObserver', 'ResizeObserver', 'cancelAnimationFrame', 'customElements', 'document', 'getComputedStyle', 'history', 'localStorage', 'location', 'matchMedia', 'navigation', 'navigator', 'requestAnimationFrame', 'sessionStorage', 'visualViewport', 'window']);
const HOST = new Set(['globalThis', 'self', 'window']);
const AMBIENT = new Map([
    ['Date', new Set(['now'])],
    ['Math', new Set(['random'])],
    ['crypto', new Set(['getRandomValues', 'randomUUID'])],
    ['performance', new Set(['now'])],
]);
const CONNECTIONS = new Set(['WebSocket', 'EventSource', 'XMLHttpRequest']);
const CALLS = new Set(['Date', 'fetch', 'setTimeout', 'setInterval', 'clearTimeout', 'clearInterval', 'addEventListener', 'removeEventListener']);
const GLOBALS = new Set([...BROWSER, ...HOST, ...AMBIENT.keys(), ...CONNECTIONS, ...CALLS]);
const DEFINERS = { ...DEFINITIONS, Component: [...DEFINITIONS.Component, 'lazy'], Html: [...DEFINITIONS.Html, 'customElement'], Mount: ['make', 'makeStream'] };

// --- [TYPES] ---------------------------------------------------------------------------

type Access = { readonly node: ESTree.Node; readonly name: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const reached = (program: Program, node: ESTree.Node): readonly Access[] =>
    program.uses(node).flatMap((use) => {
        const member = Nodes.owner(use, 'MemberExpression', 'object');
        const name = Nodes.key(member);
        return member === undefined || name === undefined ? [] : [{ node: member, name }];
    });

const accesses = (program: Program, names: ReadonlySet<string>): readonly Access[] =>
    program.globals(names.union(HOST)).flatMap((node) => {
        const name = Nodes.as(node, 'Identifier')?.name ?? '';
        const own = names.has(name) ? [{ node, name }] : [];
        return HOST.has(name) && !BROWSER.intersection(names).has(name) ? [...own, ...reached(program, node).filter((access) => names.has(access.name) && !HOST.has(access.name))] : own;
    });

const isFreshKey = (program: Program, key: Site, lifecycle: Lifecycle): boolean => {
    const origin = program.origin(key);
    const locale = Nodes.as(Nodes.as(origin, 'NewExpression')?.callee, 'MemberExpression');
    const isLocale = Nodes.key(locale) === Intl.Locale.name && program.isGlobal(locale?.object, 'Intl');
    return origin !== undefined && (isLocale || Nodes.is('ArrayExpression', 'ArrowFunctionExpression', 'FunctionExpression', 'ObjectExpression')(origin)) && (origin === key || lifecycle.evaluates(origin));
};

const allocates = (program: Program, lifecycle: Lifecycle, node: ESTree.Node): boolean =>
    lifecycle.evaluates(node, (owner) => {
        const built = Nodes.argument(owner, 0);
        const memo = program.is(built?.callee, { Function: ['memoize', 'memoizeIdempotent'] }) ? built : undefined;
        const lookup = Nodes.argument(owner, 1);
        const held = Nodes.receiver(lookup, 'getOrInsertComputed');
        const cache = Nodes.as(program.origin(held), 'NewExpression');
        const isLocal = cache?.arguments.length === 0 && lifecycle.evaluates(cache) && program.reads(held).length <= 1;
        const misses = ['Map', 'WeakMap'].some((name) => program.isGlobal(cache?.callee, name)) && (isLocal || isFreshKey(program, lookup?.arguments[0], lifecycle));
        const isReusable = memo !== undefined && !lifecycle.evaluates(memo);
        return [...lifecycle.calls(memo ?? owner).filter((site) => !isReusable || isFreshKey(program, site.arguments[0], lifecycle)), ...(misses ? [lookup] : [])];
    });

const ambient = (program: Program, { node, name }: Access): readonly ESTree.Node[] =>
    program.uses(node).flatMap((read) => {
        const member = Nodes.owner(read, 'MemberExpression', 'object');
        const creation = Nodes.owner(read, 'NewExpression', 'callee');
        const methods = AMBIENT.get(name)?.has(Nodes.key(member) ?? '') === true && member !== undefined ? program.uses(member) : [];
        const isRead = creation !== undefined && (CONNECTIONS.has(name) || (name === 'Date' && creation.arguments.length === 0));
        return [...[...(CALLS.has(name) ? [read] : []), ...methods].flatMap((use) => Nodes.call(use)?.callee ?? []), ...(isRead ? [read] : [])];
    });

const tables = (program: Program, options: unknown): readonly { readonly node: ESTree.Node; readonly name: string; readonly table: ESTree.Node | undefined }[] => {
    const modules = typeof options === 'object' && options !== null && 'tables' in options && typeof options.tables === 'object' && options.tables !== null ? new Map<string, unknown>(Object.entries(options.tables)) : new Map<string, unknown>();
    const configured = program.source.ast.body.flatMap((statement) => {
        const names = statement.type === 'ImportDeclaration' ? modules.get(statement.source.value) : undefined;
        return statement.type === 'ImportDeclaration' && Array.isArray(names) ? statement.specifiers.filter((specifier) => specifier.type === 'ImportSpecifier' && names.includes(Nodes.name(specifier.imported))).flatMap(({ local }) => program.reads(local)) : [];
    });
    return [...program.members({ HtmlKeyboard: ['shortcuts'] }), ...configured].flatMap((callee) => {
        const node = Nodes.call(callee) ?? Nodes.owner(callee, 'NewExpression', 'callee');
        return node === undefined ? [] : [{ node, name: program.text(callee), table: node.arguments[0] }];
    });
};

const isConstant = (program: Program, table: ESTree.Node, { value }: Lifecycle): boolean => !program.references(table).some(({ resolved }) => resolved?.identifiers.some((identifier) => Nodes.contains(value, identifier) && !Nodes.contains(table, identifier)));

// --- [COMPOSITION] ---------------------------------------------------------------------

const components = defineRules(import.meta.url, {
    'no-render-intl-allocation': {
        type: 'problem',
        description: 'Report an Intl formatter constructed during render',
        messages: { allocated: '`{{name}}` constructs an Intl formatter during `{{callback}}`, reuse a formatter or cache it by a stable key' },
        check: {
            Program: (_, program) => {
                const lifecycles = Lifecycle.of(program, RERUN);
                return (lifecycles.length === 0 ? [] : accesses(program, new Set(['Intl'])))
                    .flatMap(({ node }) => reached(program, node))
                    .filter(({ name }) => FORMATTERS.has(name))
                    .flatMap(({ node, name }) => program.uses(node).flatMap((use) => Nodes.owner(use, 'NewExpression', 'callee') ?? (CALLABLE.has(name) ? Nodes.call(use) : undefined) ?? []))
                    .flatMap((node) => lifecycles.map((lifecycle) => allocates(program, lifecycle, node) && { node, messageId: 'allocated' as const, data: { name: program.text(node.callee), callback: lifecycle.callback } }));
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
                const called = (selector: Parameters<Program['members']>[0]) => program.members(selector).filter((member) => Nodes.call(member) !== undefined);
                const [browser = [], hosted = []] = lifecycles.length === 0 ? [] : [BROWSER, GLOBALS.difference(BROWSER)].map((names) => accesses(program, names));
                const reads = { global: browser.map(({ node }) => node), ambient: hosted.flatMap((access) => ambient(program, access)), definition: called(DEFINERS), run: program.runs };
                const found = (['global', 'ambient', 'definition', 'run'] as const).flatMap((messageId) => reads[messageId].map((node) => lifecycles.map((lifecycle) => lifecycle.evaluates(node) && { node, messageId, data: { name: program.text(node), callback: lifecycle.callback } })));
                const factories = called(DEFINITIONS).map((node) => {
                    const enclosing = lifecycles.some(({ value }) => Nodes.contains(value, node)) ? undefined : Nodes.closest(node, Nodes.isCallable);
                    return enclosing !== undefined && (enclosing.typeParameters ?? null) === null && { node, messageId: 'factory' as const, data: { name: program.text(node) } };
                });
                const built = tables(program, option).map(
                    ({ node, name, table }) =>
                        ((table?.type === 'ArrayExpression' && table.elements.length > 0) || (table?.type === 'ObjectExpression' && table.properties.length > 0)) &&
                        !program.isSuspended(table) &&
                        lifecycles.map((lifecycle) => RENDER.has(lifecycle.callback) && lifecycle.evaluates(node) && isConstant(program, table, lifecycle) && { node, messageId: 'table' as const, data: { name, callback: lifecycle.callback } }),
                );
                return [found, factories, built];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { components };
