import { Effect } from 'effect';
import { commands, userEvent } from 'vitest/browser';

// --- [VALUES] --------------------------------------------------------------------------

const hold = Effect.acquireRelease(
    Effect.promise(() => commands.holdClipboard()),
    () => Effect.promise(() => commands.releaseClipboard()),
);

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest/browser' {
    interface BrowserCommands {
        readonly holdClipboard: () => Promise<void>;
        readonly releaseClipboard: () => Promise<void>;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const use = (action: () => Promise<void>) => Effect.andThen(hold, Effect.promise(action));

const Clipboard = { copy: use(() => userEvent.copy()), cut: use(() => userEvent.cut()), paste: use(() => userEvent.paste()) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clipboard };
