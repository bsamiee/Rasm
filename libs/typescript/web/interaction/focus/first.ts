import { Array, Effect, Option } from 'effect';
import { Command, Component, Renderer } from 'effect/ui';
import { tabbable } from 'tabbable';
import { ancestors } from '#/ancestors';

// --- [VALUES] --------------------------------------------------------------------------

// --- [OPERATIONS] ----------------------------------------------------------------------

const open = (element: Element): void =>
    ancestors(element)
        .filter((panel) => panel.matches('details:not([open]), [hidden="until-found"]'))
        .forEach((panel) => {
            panel.dispatchEvent(new Event('beforematch', { bubbles: true }));
            panel.removeAttribute('hidden');
            panel.toggleAttribute('open', panel instanceof HTMLDetailsElement);
        });

const FocusFirst = Command.make('FocusFirst', { args: { ref: Renderer.Ref } }, ({ ref }) =>
    Effect.gen(function* () {
        const { lookup } = yield* Renderer.Refs;
        const region = Option.filter(yield* lookup(ref), (node) => node instanceof HTMLElement);
        const refused = Option.flatMap(region, (node) => Option.fromNullOr(node.querySelector('[aria-invalid="true"], :user-invalid:not(form, fieldset)')));
        Option.map(refused, open);
        const target = Array.findFirst([...Option.toArray(refused), ...Option.toArray(region)], (container) => Array.head(tabbable(container, { getShadowRoot: true, includeContainer: Option.contains(refused, container) })));
        Option.map(target, (element) => element.focus({ focusVisible: true }));
        return Component.noop;
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusFirst };
