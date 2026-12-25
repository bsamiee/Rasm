import { Effect, Option } from 'effect';
import { AtomRegistry } from 'effect/reactivity';
import { TuiKeymap } from '#/keymap';
import { TuiOverlay } from '#/overlay';
import { TuiQuestion } from '#/overlays/question';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openCommandPalette = Effect.fnUntraced(function* ({ title, placeholder, empty }: { readonly title?: string | undefined; readonly placeholder?: string | undefined; readonly empty?: string | undefined } = {}) {
    const keymap = yield* TuiKeymap;
    const commands = yield* AtomRegistry.AtomRegistry.useSync((registry) => registry.get(TuiKeymap.commands));
    const chosen = yield* TuiQuestion.ask({
        title,
        filter: { placeholder, empty },
        placement: TuiOverlay.Placement.cases.Aligned.make({ vertical: 'start' }),
        answers: commands.filter(({ reachable, searchable }) => reachable && searchable).map(({ id, title: name, group, keys, keywords, enabled, checked }) => ({ label: `${checked ? '✓ ' : ''}${group === undefined ? name : `${group}: ${name}`}`, detail: keys, keywords, disabled: !enabled, value: Option.some(id) })),
        dismissed: Option.none<string>(),
    });
    return Option.filter(chosen, keymap.run);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openCommandPalette };
