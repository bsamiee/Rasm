import { Effect, Option, String } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { Keyboard } from '#/keyboard';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiQuestion } from '#/overlays/question';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openCommandPalette = Effect.fnUntraced(function* ({ title, placeholder, empty }: { readonly title?: string | undefined; readonly placeholder?: string | undefined; readonly empty?: string | undefined } = {}) {
    const { run } = yield* TuiKeymap;
    const commands = yield* AtomRegistry.AtomRegistry.useSync((registry) => {
        registry.refresh(Keyboard.commands);
        return registry.get(Keyboard.commands);
    });
    const commandId = yield* TuiQuestion.ask({
        title,
        filter: { placeholder, empty },
        placement: TuiOverlay.Placement.cases.Aligned.make({ vertical: 'start' }),
        answers: commands
            .filter(({ reachable, searchable }) => reachable && searchable)
            .map(({ id, title: name, description, group, keys, keywords = [], enabled, checked }) => ({
                label: group === undefined ? name : `${group}: ${name}`,
                detail: [keys.join(', '), description ?? ''].filter(String.isNonEmpty).join('  '),
                keywords: [...keywords],
                checked,
                disabled: !enabled,
                value: Option.some(id),
            })),
        dismissed: Option.none<string>(),
    });
    return Option.filter(commandId, run);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openCommandPalette };
