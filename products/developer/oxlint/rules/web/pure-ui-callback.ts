import type { ESTree } from '@oxlint/plugins';
import { Components } from '#/ast/components';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIFECYCLE = ['head', 'init', 'onPropsChange', 'parts', 'subscriptions', 'update', 'view'];
const RENDER = new Set(['parts', 'view']);
const BROWSER = new Set(['IntersectionObserver', 'MutationObserver', 'ResizeObserver', 'cancelAnimationFrame', 'customElements', 'document', 'getComputedStyle', 'history', 'localStorage', 'location', 'matchMedia', 'navigator', 'requestAnimationFrame', 'sessionStorage', 'window']);
const DEFINERS = { Component: ['lazy'], Html: ['customElement'], Mount: ['make', 'makeStream'] };
const RUNNERS = { Effect: /^run/u };

// --- [COMPOSITION] ---------------------------------------------------------------------

const pureUiCallback = Rule.make(import.meta.url, {
    type: 'problem',
    description: 'Report browser reads, effect runs, and component definitions inside UI lifecycle callbacks',
    messages: {
        global: '`{{name}}` reads the browser inside `{{callback}}`, which also runs on the server and in tests, move it to `Mount.make`, `HtmlCommand`, or `HtmlSubscription`',
        definition: '`{{name}}` defines a new component on each render and loses its state, declare it at module scope',
        factory: '`{{name}}` defines a component inside a runtime closure, declare it at module scope and pass dependencies through props or context',
        run: '`{{name}}` runs an effect inside `{{callback}}`, return a `Command`, a `Subscription`, or a message',
        shortcuts: '`HtmlKeyboard.shortcuts` builds a constant keymap inside `{{callback}}` on every render, declare it outside render',
    },
    check: {
        Program: (_, { sourceCode }) => {
            const definitions = Components.definitions(sourceCode);
            const callbacks = Components.callbacks(sourceCode, LIFECYCLE);
            const within = (nodes: readonly ESTree.Node[], messageId: 'definition' | 'global' | 'run') =>
                nodes.flatMap((node) => callbacks.filter(({ value }) => Nodes.contains(value, node)).map(({ callback }) => ({ node, messageId, data: { name: sourceCode.getText(node), callback } })));
            return [
                ...definitions.flatMap((node) => {
                    const enclosing = callbacks.some(({ value }) => Nodes.contains(value, node)) ? undefined : Nodes.closest(node, Nodes.isCallable);
                    return enclosing !== undefined && (enclosing.typeParameters ?? null) === null ? [{ node, messageId: 'factory', data: { name: sourceCode.getText(node) } }] : [];
                }),
                ...within(Scopes.globals(sourceCode, BROWSER), 'global'),
                ...within([...definitions, ...Members.uses(sourceCode, DEFINERS)], 'definition'),
                ...within(Members.uses(sourceCode, RUNNERS), 'run'),
                ...Members.uses(sourceCode, { HtmlKeyboard: ['shortcuts'] }).flatMap((member) => {
                    const call = Nodes.call(member);
                    const table = call?.arguments[0];
                    return call === undefined || table?.type !== 'ArrayExpression' || table.elements.length === 0 || Nodes.isSuspended(sourceCode, table)
                        ? []
                        : callbacks
                              .filter(({ callback, value }) => RENDER.has(callback) && Nodes.contains(value, call))
                              .filter(({ value }) => !Scopes.references(sourceCode, table).some(({ resolved }) => resolved?.identifiers.some((identifier) => Nodes.contains(value, identifier) && !Nodes.contains(table, identifier)) === true))
                              .map(({ callback }) => ({ node: call, messageId: 'shortcuts', data: { callback } }));
                }),
            ];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { pureUiCallback };
