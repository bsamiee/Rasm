import type { AtomRegistry } from 'effect/reactivity';
import type { View } from 'effect/ui';
import type { Html } from 'effect/ui/html';
import type { ButtonElement } from 'effect/ui/kit';
import { ActionMenu } from '#/actions/menu';

// --- [OPERATIONS] ----------------------------------------------------------------------

const RadialMenu = <Msg, R = never>(
    h: Html.H<Msg>,
    options: {
        readonly key?: string | undefined;
        readonly label: string;
        readonly trigger?: ButtonElement<Msg, R> | undefined;
        readonly openOn?: 'press' | 'context-menu' | undefined;
        readonly over?: View.Input<Msg, R>;
        readonly actions: ActionMenu<Msg, R>['actions'];
        readonly radius?: number | undefined;
    },
): View.Child<Msg, R | AtomRegistry.AtomRegistry> => ActionMenu(h, { radius: 96, ...options });

// --- [EXPORTS] -------------------------------------------------------------------------

export { RadialMenu };
