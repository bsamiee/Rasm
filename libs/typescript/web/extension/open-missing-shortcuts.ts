import { Effect } from 'effect';
import { ExtensionError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openMissingShortcuts = Effect.gen(function* () {
    const { commands = {} } = browser.runtime.getManifest();
    const currentCommands = yield* ExtensionError.call('commands', () => browser.commands.getAll(), { _tag: 'Unreadable' });
    const isMissing = currentCommands.some(({ name = '', shortcut }) => shortcut === '' && commands[name]?.suggested_key !== undefined);
    yield* isMissing ? ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' })) : Effect.void;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openMissingShortcuts };
