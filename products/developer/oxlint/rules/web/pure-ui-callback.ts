import { defineRule, type ESTree } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['head', 'init', 'onPropsChange', 'subscriptions', 'update', 'view'];
const BROWSER = new Set(['IntersectionObserver', 'MutationObserver', 'ResizeObserver', 'cancelAnimationFrame', 'customElements', 'document', 'getComputedStyle', 'history', 'localStorage', 'location', 'matchMedia', 'navigator', 'requestAnimationFrame', 'sessionStorage', 'window']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const pureUiCallback = defineRule({
    meta: {
        type: 'problem',
        messages: {
            global: '`{{name}}` reads the browser inside `{{callback}}`, which also runs on the server and in tests, move it to `Mount.make`, `HtmlCommand`, or `HtmlSubscription`',
            definition: '`{{name}}` defines a new component on each render and loses its state, declare it at module scope',
            run: '`{{name}}` runs an effect inside `{{callback}}`, return a `Command`, a `Subscription`, or a message',
        },
    },
    create: (context) => {
        const { sourceCode } = context;
        return {
            Program: () => {
                const callbacks = Members.uses(sourceCode, { Component: ['define'], Html: ['component'], OpenTui: ['component'] }).flatMap((member) => {
                    const make = member.parent?.parent;
                    const spec = Nodes.key(make) === 'make' && make?.parent?.type === 'CallExpression' ? make.parent.arguments[0] : undefined;
                    return LIFECYCLE.flatMap((callback) => {
                        const value = Nodes.property(spec, callback);
                        return value === undefined ? [] : [{ callback, value }];
                    });
                });
                const report = (nodes: readonly ESTree.Node[], messageId: 'definition' | 'global' | 'run') => nodes.forEach((node) => callbacks.filter(({ value }) => Nodes.contains(value, node)).forEach(({ callback }) => context.report({ node, messageId, data: { name: sourceCode.getText(node), callback } })));
                if (callbacks.length > 0) {
                    report(Scopes.globals(sourceCode, BROWSER), 'global');
                    report(Members.uses(sourceCode, { Component: ['define', 'lazy'], Html: ['component', 'customElement'], Mount: ['make', 'makeStream'], OpenTui: ['component'] }), 'definition');
                    report(Members.uses(sourceCode, { Effect: /^run/u }), 'run');
                }
            },
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pureUiCallback };
