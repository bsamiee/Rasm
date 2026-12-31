import { type DisplayHotkey, detectPlatform, formatForDisplay, getKeyboardLayoutStore, type HotkeyPlatform, type KeyboardLayoutMap } from '@tanstack/hotkeys';
import type { Html } from 'effect/ui/html';
import { Part } from '#/part';

// --- [VALUES] --------------------------------------------------------------------------

const spokenLabels = { mac: { Meta: 'Command' }, windows: { Control: 'Control', Meta: 'Windows' }, linux: { Control: 'Control' } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

interface Options {
    readonly keys: DisplayHotkey;
    readonly platform?: HotkeyPlatform | undefined;
    readonly layoutMap?: KeyboardLayoutMap | null;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const labels = ({ keys, platform = detectPlatform(), layoutMap = getKeyboardLayoutStore().state }: Options) => {
    const options = { platform, ...(layoutMap !== null && { layoutMap }) };
    return { visible: formatForDisplay(keys, options), spoken: formatForDisplay(keys, { ...options, useSymbols: false, keyLabels: spokenLabels[platform], separatorToken: ' ', sequenceSeparator: ', ' }) };
};

const DisplayShortcut = Object.assign(
    <Msg>(h: Html.H<Msg>, options: Options) => {
        const { visible, spoken } = labels(options);
        return Part(h.kbd, 'shortcut').children(h.span.attrs({ 'aria-hidden': 'true', dir: 'ltr' }).children(visible), h.span.attr('data-visually-hidden', '').children(spoken));
    },
    { labels },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DisplayShortcut };
