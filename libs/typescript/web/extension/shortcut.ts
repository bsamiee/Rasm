import { type HotkeyChord, normalizeHotkey } from '@tanstack/hotkeys';
import { Data, Effect, Option, Predicate } from 'effect';
import { ExtensionError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionShortcut extends Data.Class<{ readonly name: string; readonly description: string; readonly keys: string; readonly suggestion: Option.Option<HotkeyChord> }> {
    static readonly list = ExtensionError.call('commands', () => Promise.all([browser.commands.getAll(), browser.runtime.getPlatformInfo()]), { _tag: 'Unreadable' }).pipe(
        Effect.map(([commands, { os }]) => {
            const { commands: declared = {} } = browser.runtime.getManifest();
            return commands.map(({ name = '', description = '', shortcut = '' }) => new ExtensionShortcut({ name, description, keys: shortcut, suggestion: suggestion(declared[name]?.suggested_key, os) }));
        }),
    );

    static readonly openSettings = ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' }));

    static readonly openMissing = Effect.fnUntraced(function* <E = never, R = never>(open?: Effect.Effect<unknown, E, R>) {
        const shortcuts = yield* ExtensionShortcut.list;
        yield* shortcuts.some(({ isMissing }) => isMissing) ? (open ?? ExtensionShortcut.openSettings) : Effect.void;
    });

    get isMissing(): boolean {
        return this.keys === '' && Option.isSome(this.suggestion);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const suggestion = (suggested: NonNullable<chrome.runtime.ManifestV3['commands']>[string]['suggested_key'], os: chrome.runtime.PlatformInfo['os']) => {
    const keys: Partial<Record<chrome.runtime.PlatformInfo['os'] | 'default', string | undefined>> = Predicate.isObject(suggested) ? { ...suggested, cros: suggested.chromeos, win: suggested.windows } : { default: suggested };
    return Option.map(Option.fromNullishOr(keys[os] ?? keys.default), (key) => normalizeHotkey(key.replaceAll(/\bCtrl\b/gv, 'Mod').replaceAll('MacCtrl', 'Control')));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionShortcut };
