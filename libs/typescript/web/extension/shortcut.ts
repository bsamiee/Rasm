import { detectPlatform, type HotkeyChord, normalizeHotkey, type ResolvableModifier, resolvePlatformHotkey } from '@tanstack/hotkeys';
import { Data, Effect, Option, Predicate, type Record } from 'effect';
import { ExtensionError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const manifestKeys: Record.ReadonlyRecord<string, HotkeyChord | ResolvableModifier> = {
    Ctrl: 'Mod',
    MacCtrl: 'Control',
    Search: 'Meta',
    Up: 'ArrowUp',
    Down: 'ArrowDown',
    Left: 'ArrowLeft',
    Right: 'ArrowRight',
    Comma: '[Comma]',
    Period: '[Period]',
    MediaNextTrack: 'MediaTrackNext',
    MediaPrevTrack: 'MediaTrackPrevious',
};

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
    const platform = detectPlatform(os);
    const keys = Predicate.isObject(suggested) ? resolvePlatformHotkey({ default: suggested.default, mac: suggested.mac, windows: suggested.windows, linux: os === 'cros' ? suggested.chromeos : suggested.linux }, platform) : suggested;
    return Option.map(Option.fromNullishOr(keys), (key) =>
        normalizeHotkey(
            key
                .split('+')
                .map((part) => manifestKeys[part] ?? part)
                .join('+'),
            platform,
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtensionShortcut };
