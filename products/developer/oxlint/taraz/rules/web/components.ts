import type { ESTree, SourceCode } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const RERUN = ['head', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
const INTL = new Set(['Intl', 'globalThis', 'window', 'self']);
const FORMATTERS = new Set(Object.getOwnPropertyNames(Intl).filter((name) => /^[A-Z]/u.test(name) && name !== Intl.Locale.name));
const CALLABLE = new Set([Intl.Collator.name, Intl.DateTimeFormat.name, Intl.NumberFormat.name]);
const LIFECYCLE = ['init', ...RERUN];
const RENDER = new Set(['parts', 'view']);
const BROWSER = new Set(['IntersectionObserver', 'MutationObserver', 'ResizeObserver', 'cancelAnimationFrame', 'customElements', 'document', 'getComputedStyle', 'history', 'localStorage', 'location', 'matchMedia', 'navigation', 'navigator', 'requestAnimationFrame', 'sessionStorage', 'visualViewport', 'window']);
const HOST = new Set(['globalThis', 'self']);
const AMBIENT = new Map([
    ['Date', new Set(['now'])],
    ['Math', new Set(['random'])],
    ['crypto', new Set(['getRandomValues', 'randomUUID'])],
    ['performance', new Set(['now'])],
]);
const CONNECTIONS = new Set(['WebSocket', 'EventSource', 'XMLHttpRequest']);
const CALLS = new Set(['Date', 'fetch', 'setTimeout', 'setInterval', 'clearTimeout', 'clearInterval', 'addEventListener', 'removeEventListener']);
const GLOBALS = new Set([...BROWSER, ...HOST, ...AMBIENT.keys(), ...CONNECTIONS, ...CALLS]);
const DEFINERS = { Component: ['lazy'], Html: ['customElement'], Mount: ['make', 'makeStream'] };
const RUNNERS = { Effect: /^run(?:Fork|Callback|(?:Promise|Sync)(?:Exit)?)(?:With)?$/u };

// --- [OPERATIONS] ----------------------------------------------------------------------

const fresh = Nodes.is('ArrayExpression', 'ArrowFunctionExpression', 'FunctionExpression', 'ObjectExpression');
const freshKey = (sourceCode: SourceCode, key: ESTree.Node | undefined, evaluates: (node: ESTree.Node) => boolean): boolean => {
    const origin = Scopes.origin(sourceCode, key);
    const createsLocale = origin?.type === 'NewExpression' && origin.callee.type === 'MemberExpression' && Nodes.key(origin.callee) === Intl.Locale.name && Scopes.isGlobal(sourceCode, origin.callee.object, 'Intl');
    return (fresh(origin) || createsLocale) && (origin === key || evaluates(origin));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const components = Rule.family(import.meta.url, {
    'no-render-intl-allocation': {
        type: 'problem',
        description: 'Report an Intl formatter constructed during render',
        messages: {
            allocated: '`{{name}}` constructs an Intl formatter during `{{callback}}`, reuse a formatter or cache it by a stable key',
        },
        check: {
            Program: (_, { sourceCode }) => {
                const callbacks = Components.callbacks(sourceCode, RERUN).map((lifecycle) => {
                    const evaluates = (node: ESTree.Node) => Components.evaluates(node, lifecycle.value, (owner) => Components.calls(sourceCode, owner, lifecycle));
                    return {
                        callback: lifecycle.callback,
                        allocates: (node: ESTree.Node) =>
                            Components.evaluates(node, lifecycle.value, (owner) => {
                                const call = owner.parent?.type === 'CallExpression' ? owner.parent : undefined;
                                const memo = call?.arguments[0] === owner && Members.is(sourceCode, call.callee, { Function: ['memoize', 'memoizeIdempotent'] }) ? call : undefined;
                                const method = call?.callee;
                                const receiver = method?.type === 'MemberExpression' && Nodes.key(method) === 'getOrInsertComputed' && call?.arguments[1] === owner ? method.object : undefined;
                                const cache = Scopes.origin(sourceCode, receiver);
                                const local = cache?.type === 'NewExpression' && cache.arguments.length === 0 && evaluates(cache) && Scopes.reads(receiver === undefined ? undefined : Scopes.resolve(sourceCode, receiver)).length <= 1;
                                const misses = cache?.type === 'NewExpression' && (Scopes.isGlobal(sourceCode, cache.callee, 'Map') || Scopes.isGlobal(sourceCode, cache.callee, 'WeakMap')) && (local || freshKey(sourceCode, call?.arguments[0], evaluates));
                                const reusable = memo !== undefined && !evaluates(memo);
                                return [...Components.calls(sourceCode, memo ?? owner, lifecycle).filter((site) => !reusable || freshKey(sourceCode, site.arguments[0], evaluates)), ...(misses ? [call] : [])];
                            }),
                    };
                });
                return (callbacks.length === 0 ? [] : Scopes.globals(sourceCode, INTL)).flatMap((global) => {
                    const { parent } = global;
                    const qualified = parent?.type === 'MemberExpression' && parent.object === global && Nodes.key(parent) === 'Intl' ? parent : undefined;
                    const intl = global.type === 'Identifier' && global.name === 'Intl' ? global : qualified;
                    return (intl === undefined ? [] : Scopes.uses(sourceCode, intl)).flatMap((namespace) => {
                        const member = namespace.parent;
                        const name = member?.type === 'MemberExpression' && member.object === namespace ? Nodes.key(member) : undefined;
                        return member === null || name === undefined || !FORMATTERS.has(name)
                            ? []
                            : Scopes.uses(sourceCode, member).flatMap((factory) => {
                                  const allocated = factory.parent;
                                  const constructs = (allocated?.type === 'NewExpression' || (allocated?.type === 'CallExpression' && CALLABLE.has(name))) && allocated.callee === factory;
                                  return constructs ? callbacks.filter(({ allocates }) => allocates(allocated)).map(({ callback }) => ({ node: allocated, messageId: 'allocated', data: { name: sourceCode.getText(allocated.callee), callback } })) : [];
                              });
                    });
                });
            },
        },
    },
    'pure-ui-callback': {
        type: 'problem',
        description: 'Report browser reads, effect runs, and component definitions inside UI lifecycle callbacks',
        messages: {
            global: '`{{name}}` reads the browser inside `{{callback}}`, which also runs on the server and in tests, move it to `Mount.make`, `HtmlCommand`, or `HtmlSubscription`',
            ambient: '`{{name}}` reads time, randomness, or network data inside `{{callback}}`, supply that value through props, model, or a Command result',
            definition: '`{{name}}` defines a new component on each render and loses its state, declare it at module scope',
            factory: '`{{name}}` defines a component inside a runtime closure, declare it at module scope and pass dependencies through props or context',
            run: '`{{name}}` runs an effect inside `{{callback}}`, return a `Command`, a `Subscription`, or a message',
            shortcuts: '`HtmlKeyboard.shortcuts` builds a constant keymap inside `{{callback}}` on every render, declare it outside render',
        },
        check: {
            Program: (_, { sourceCode }) => {
                const definitions = Components.definitions(sourceCode).filter((member) => Nodes.call(member) !== undefined);
                const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
                const evaluates = (node: ESTree.Node, lifecycle: (typeof callbacks)[number]) => Components.evaluates(node, lifecycle.value, (owner) => Components.calls(sourceCode, owner, lifecycle));
                const within = (nodes: readonly ESTree.Node[], messageId: 'ambient' | 'definition' | 'global' | 'run') => nodes.flatMap((node) => callbacks.filter((lifecycle) => evaluates(node, lifecycle)).map(({ callback }) => ({ node, messageId, data: { name: sourceCode.getText(node), callback } })));
                const accesses = (callbacks.length === 0 ? [] : Scopes.globals(sourceCode, GLOBALS)).filter(Nodes.is('Identifier')).flatMap((global) =>
                    HOST.has(global.name)
                        ? Scopes.uses(sourceCode, global).flatMap((use) => {
                              const member = use.parent;
                              const name = member?.type === 'MemberExpression' && member.object === use ? Nodes.key(member) : undefined;
                              return member === null || name === undefined || !GLOBALS.has(name) || HOST.has(name) ? [] : [{ node: member, name }];
                          })
                        : [{ node: global, name: global.name }],
                );
                return [
                    definitions.flatMap((node) => {
                        const enclosing = callbacks.some(({ value }) => Nodes.contains(value, node)) ? undefined : Nodes.closest(node, Nodes.isCallable);
                        return enclosing !== undefined && (enclosing.typeParameters ?? null) === null ? [{ node, messageId: 'factory', data: { name: sourceCode.getText(node) } }] : [];
                    }),
                    within(
                        accesses.filter(({ name }) => BROWSER.has(name)).map(({ node }) => node),
                        'global',
                    ),
                    within(
                        accesses
                            .filter(({ name }) => !BROWSER.has(name))
                            .flatMap(({ node, name }) =>
                                Scopes.uses(sourceCode, node).flatMap((read) => {
                                    const site = read.parent;
                                    const method = site?.type === 'MemberExpression' && site.object === read ? Nodes.key(site) : undefined;
                                    const called = CALLS.has(name) ? Nodes.call(read) : undefined;
                                    const ambient =
                                        site === null || method === undefined || AMBIENT.get(name)?.has(method) !== true
                                            ? []
                                            : Scopes.uses(sourceCode, site).flatMap((use) => {
                                                  const invoked = Nodes.call(use);
                                                  return invoked === undefined ? [] : [invoked.callee];
                                              });
                                    const now = site?.type === 'NewExpression' && site.callee === read && (CONNECTIONS.has(name) || (name === 'Date' && site.arguments.length === 0));
                                    return [...(called === undefined ? [] : [called.callee]), ...ambient, ...(now ? [read] : [])];
                                }),
                            ),
                        'ambient',
                    ),
                    within([...definitions, ...Members.uses(sourceCode, DEFINERS).filter((member) => Nodes.call(member) !== undefined)], 'definition'),
                    within(
                        Members.uses(sourceCode, RUNNERS).flatMap((member) => {
                            const contextual = Members.of(sourceCode, member)?.name.endsWith('With') === true;
                            return Scopes.uses(sourceCode, member).flatMap((use) => {
                                const call = Nodes.call(use);
                                const launched = contextual && call !== undefined ? Scopes.uses(sourceCode, call) : [];
                                return (contextual ? launched : [use]).filter((each) => Nodes.call(each) !== undefined || Pipes.steps(sourceCode, each.parent).indexOf(each) > 0);
                            });
                        }),
                        'run',
                    ),
                    Members.uses(sourceCode, { HtmlKeyboard: ['shortcuts'] }).flatMap((member) => {
                        const call = Nodes.call(member);
                        const table = call?.arguments[0];
                        return call === undefined || table?.type !== 'ArrayExpression' || table.elements.length === 0 || Nodes.isSuspended(sourceCode, table)
                            ? []
                            : callbacks
                                  .filter((lifecycle) => RENDER.has(lifecycle.callback) && evaluates(call, lifecycle))
                                  .filter(({ value }) => !Scopes.references(sourceCode, table).some(({ resolved }) => resolved?.identifiers.some((identifier) => Nodes.contains(value, identifier) && !Nodes.contains(table, identifier))))
                                  .map(({ callback }) => ({ node: call, messageId: 'shortcuts', data: { callback } }));
                    }),
                ];
            },
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { components };
