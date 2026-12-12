import { defineRule, type ESTree } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['head', 'init', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
const RENDER = new Set(['parts', 'view']);
const BROWSER = new Set(['IntersectionObserver', 'MutationObserver', 'ResizeObserver', 'cancelAnimationFrame', 'customElements', 'document', 'getComputedStyle', 'history', 'localStorage', 'location', 'matchMedia', 'navigator', 'requestAnimationFrame', 'sessionStorage', 'window']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const pureUiCallback = defineRule({
    meta: {
        type: 'problem',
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
                const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
                const report = (nodes: readonly ESTree.Node[], messageId: 'definition' | 'global' | 'run') => nodes.forEach((node) => callbacks.filter(({ value }) => Nodes.contains(value, node)).forEach(({ callback }) => context.report({ node, messageId, data: { name: sourceCode.getText(node), callback } })));
                Components.definitions(sourceCode).forEach((node) => {
                    if (callbacks.some(({ value }) => Nodes.contains(value, node))) {
                        return;
                    }
                    const enclosing = Nodes.closest(node, Nodes.isCallable);
                    if (enclosing !== undefined && (enclosing.typeParameters ?? null) === null) {
                        context.report({ node, messageId: 'factory', data: { name: sourceCode.getText(node) } });
                    }
                });
                if (callbacks.length > 0) {
                    report(Scopes.globals(sourceCode, BROWSER), 'global');
                    report(Members.uses(sourceCode, { Component: ['define', 'lazy'], Html: ['component', 'customElement'], Mount: ['make', 'makeStream'], OpenTui: ['component'] }), 'definition');
                    report(Members.uses(sourceCode, { Effect: /^run/u }), 'run');
                    Members.uses(sourceCode, { HtmlKeyboard: ['shortcuts'] }).forEach((member) => {
                        const call = member.parent;
                        const table = call?.type === 'CallExpression' && call.callee === member ? call.arguments[0] : undefined;
                        if (call === null || table?.type !== 'ArrayExpression' || table.elements.length === 0 || /\bthis\b/u.test(sourceCode.getText(table))) {
                            return;
                        }
                        callbacks
                            .filter(({ callback, value }) => RENDER.has(callback) && Nodes.contains(value, call))
                            .filter(({ value }) => !Scopes.references(sourceCode, table).some(({ resolved }) => resolved?.identifiers.some((identifier) => Nodes.contains(value, identifier) && !Nodes.contains(table, identifier)) === true))
                            .forEach(({ callback }) => context.report({ node: call, messageId: 'shortcuts', data: { callback } }));
                    });
                }
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pureUiCallback };
