import { Array, Context, type Effect, Record } from 'effect';
import { type Subscription, UiAtom } from 'effect/ui';
import { ListNavigation } from 'effect/ui/kit';
import { Keyboard } from '#/keyboard';

// --- [VALUES] --------------------------------------------------------------------------

const DIRECTIONS = { next: 1, previous: -1, up: -1, down: 1, left: -1, right: 1 } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Registration = Parameters<TuiKeymap['Service']['register']>[0];

type Shortcut = Omit<NonNullable<Registration['shortcuts']>[number], 'run'>;

declare module 'effect/ui/Command' {
    interface FrameworkServices {
        readonly Keymap: TuiKeymap;
    }
}

class TuiKeymap extends Context.Service<TuiKeymap, Effect.Success<ReturnType<typeof Keyboard.make>>>()('@rasm/tui/keymap/TuiKeymap') {
    static readonly shared = { hints: UiAtom.share(Keyboard.hints, { name: 'Hints', schema: Keyboard.Hints }) };

    static readonly keys = (on: Shortcut['on']) => TuiKeymap.useSync((keymap) => keymap.keys(on));

    static readonly format = (on: Shortcut['on']) => TuiKeymap.useSync((keymap) => keymap.keys(on).join(', '));

    static readonly subscribe = <const Shortcuts extends readonly (Shortcut & { readonly message: unknown })[]>(shortcuts: Shortcuts, priority: NonNullable<Registration['priority']> = 'default'): Subscription.Subscription<Shortcuts[number]['message'], TuiKeymap> =>
        Keyboard.attach(TuiKeymap, `@rasm/tui/Keymap/${priority}`, Record.fromEntries(shortcuts.map((shortcut: Shortcuts[number], index) => [String(index), shortcut])), (run) => ({ priority, shortcuts: shortcuts.map((shortcut, index) => ({ ...shortcut, run: run(String(index)) })) }));

    static readonly navigationShortcuts = <A, Msg>(
        order: Array.NonEmptyReadonlyArray<A>,
        current: A,
        {
            message,
            title,
            directions = ['next', 'previous'],
            loop = 'wrap',
        }: { readonly message: (target: A) => Msg; readonly title?: ((target: A) => string | undefined) | undefined; readonly directions?: readonly (keyof typeof DIRECTIONS)[] | undefined; readonly loop?: Exclude<ListNavigation.Loop, 'escape'> | undefined },
    ): readonly { readonly on: keyof typeof DIRECTIONS; readonly message: Msg; readonly title: string | undefined }[] =>
        directions.map((on) => {
            const target = Array.getUnsafe(order, ListNavigation.step(order.indexOf(current), order.length - 1, DIRECTIONS[on], loop));
            return { on, message: message(target), title: title?.(target) };
        });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { TuiKeymap };
