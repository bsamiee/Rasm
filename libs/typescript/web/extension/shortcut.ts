import { Data, Effect, Predicate, Record, UndefinedOr } from 'effect';
import { ExtensionError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const PLATFORMS: Partial<Record<chrome.runtime.PlatformInfo['os'], 'chromeos' | 'linux' | 'mac' | 'windows'>> = { cros: 'chromeos', linux: 'linux', mac: 'mac', win: 'windows' };

const MAC_MODIFIERS = { MacCtrl: '⌃', Alt: '⌥', Shift: '⇧', Ctrl: '⌘', Command: '⌘' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

class ExtensionShortcut extends Data.Class<{ readonly name: string; readonly description: string; readonly keys: string; readonly suggestion: string }> {
    static readonly list = ExtensionError.call('commands', () => Promise.all([browser.commands.getAll(), browser.runtime.getPlatformInfo()]), { _tag: 'Unreadable' }).pipe(
        Effect.map(([commands, { os }]) => {
            const { commands: declared = {} } = browser.runtime.getManifest();
            return commands.map(({ name = '', description = '', shortcut = '' }) => new ExtensionShortcut({ name, description, keys: shortcut, suggestion: write(declared[name]?.suggested_key, os) }));
        }),
    );

    static readonly openSettings = ExtensionError.call('shortcuts page', () => browser.tabs.create({ url: 'chrome://extensions/shortcuts' }));

    static readonly openMissing = <E = never, R = never>(open?: Effect.Effect<unknown, E, R>): Effect.Effect<void, ExtensionError | E, R> =>
        Effect.asVoid(Effect.flatMap(ExtensionShortcut.list, (shortcuts): Effect.Effect<unknown, ExtensionError | E, R> => (shortcuts.some(({ isMissing }) => isMissing) ? (open ?? ExtensionShortcut.openSettings) : Effect.void)));

    get isMissing(): boolean {
        return this.keys === '' && this.suggestion !== '';
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const write = (suggested: NonNullable<chrome.runtime.ManifestV3['commands']>[string]['suggested_key'], os: chrome.runtime.PlatformInfo['os']): string => {
    const platform = PLATFORMS[os];
    const key = Predicate.isObject(suggested) ? (UndefinedOr.map(platform, (name) => suggested[name]) ?? suggested.default ?? '') : (suggested ?? '');
    const parts = key.split('+');
    return os === 'mac' ? `${Record.collect(MAC_MODIFIERS, (name, symbol) => (parts.includes(name) ? symbol : '')).join('')}${parts.filter((part) => !Object.hasOwn(MAC_MODIFIERS, part)).join('')}` : key;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionShortcut };
