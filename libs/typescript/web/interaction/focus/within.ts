import { Array, Effect, Option } from 'effect';
import { Command, Component, Renderer } from 'effect/ui';
import { tabbable } from 'tabbable';

// --- [OPERATIONS] ----------------------------------------------------------------------

const FocusWithin = Command.make('FocusWithin', { args: { ref: Renderer.Ref } }, ({ ref }) =>
    Renderer.Refs.use((refs) => refs.lookup(ref)).pipe(
        Effect.map((found) =>
            Option.gen(function* () {
                const region = yield* Option.filter(found, (node) => node instanceof HTMLElement);
                const reached = tabbable(region, { getShadowRoot: true });
                const invalid = Array.findFirst(reached, (element) => element.matches('[aria-invalid="true"], [aria-invalid="true"] *'));
                const target = yield* Option.orElse(invalid, () => Array.head(reached));
                target.focus({ focusVisible: true });
            }),
        ),
        Effect.as(Component.noop),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FocusWithin };
