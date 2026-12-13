import { defineRule, type ESTree } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['head', 'init', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
const RENDER = new Set(['parts', 'view']);
const BROWSER = new Set(['IntersectionObserver', 'MutationObserver', 'ResizeObserver', 'cancelAnimationFrame', 'customElements', 'document', 'getComputedStyle', 'history', 'localStorage', 'location', 'matchMedia', 'navigator', 'requestAnimationFrame', 'sessionStorage', 'window']);
const EFFECT_RUN = /^run/u;

// --- [COMPOSITION] ---------------------------------------------------------------------

const pureUiCallback = defineRule({
    meta: {
        type: 'problem',
        docs: { description: 'Report browser reads, effect runs, and component definitions inside UI lifecycle callbacks', recommended: 'recommended' },
        messages: {
            global: '`{{name}}` reads the browser inside `{{callback}}`, which also runs on the server and in tests, move it to `Mount.make`, `HtmlCommand`, or `HtmlSubscription`',
            definition: '`{{name}}` defines a new component on each render and loses its state, declare it at module scope',
            factory: '`{{name}}` defines a component inside a runtime closure, declare it at module scope and pass dependencies through props or context',
            run: '`{{name}}` runs an effect inside `{{callback}}`, return a `Command`, a `Subscription`, or a message',
            shortcuts: '`HtmlKeyboard.shortcuts` builds a constant keymap inside `{{callback}}` on every render, declare it outside render',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () => {
                const definitions = Components.definitions(sourceCode);
                const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
                const inCallback = (nodes: readonly ESTree.Node[], messageId: 'definition' | 'global' | 'run') => nodes.flatMap((node) => callbacks.filter(({ value }) => Nodes.contains(value, node)).map(({ callback }) => ({ node, messageId, data: { name: sourceCode.getText(node), callback } })));

                const factoryFindings = definitions.flatMap((node) => {
                    const enclosing = callbacks.some(({ value }) => Nodes.contains(value, node)) ? undefined : Nodes.closest(node, Nodes.isCallable);
                    return enclosing !== undefined && (enclosing.typeParameters ?? null) === null ? [{ node, messageId: 'factory' as const, data: { name: sourceCode.getText(node) } }] : [];
                });

                const callbackFindings =
                    callbacks.length === 0
                        ? []
                        : [
                              ...inCallback(Scopes.globals(sourceCode, BROWSER), 'global'),
                              ...inCallback([...definitions, ...Members.uses(sourceCode, { Component: ['lazy'], Html: ['customElement'], Mount: ['make', 'makeStream'] })], 'definition'),
                              ...inCallback(Members.uses(sourceCode, { Effect: EFFECT_RUN }), 'run'),
                              ...Members.uses(sourceCode, { HtmlKeyboard: ['shortcuts'] }).flatMap((member) => {
                                  const call = member.parent;
                                  const table = call?.type === 'CallExpression' && call.callee === member ? call.arguments[0] : undefined;
                                  return call !== null && table?.type === 'ArrayExpression' && table.elements.length > 0 && !Nodes.has(sourceCode, table, { matches: ({ type }) => type === 'ThisExpression' })
                                      ? callbacks
                                            .filter(({ callback, value }) => RENDER.has(callback) && Nodes.contains(value, call))
                                            .filter(({ value }) => !Scopes.references(sourceCode, table).some(({ resolved }) => resolved?.identifiers.some((identifier) => Nodes.contains(value, identifier) && !Nodes.contains(table, identifier)) === true))
                                            .map(({ callback }) => ({ node: call, messageId: 'shortcuts' as const, data: { callback } }))
                                      : [];
                              }),
                          ];

                [...factoryFindings, ...callbackFindings].forEach((finding) => context.report(finding));
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pureUiCallback };
