import type { ESTree } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['head', 'init', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const pureUiCallback = Rule.make(import.meta.url, {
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
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pureUiCallback };
