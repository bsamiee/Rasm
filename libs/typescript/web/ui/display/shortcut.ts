import { type DisplayHotkey, detectPlatform, formatForDisplay, type HotkeyPlatform } from '@tanstack/hotkeys';
import type { Html } from 'effect/ui/html';
import { decorate } from '#/decorate';

// --- [VALUES] --------------------------------------------------------------------------

const spokenLabels = { mac: { Meta: 'Command' }, windows: { Control: 'Control', Meta: 'Windows' }, linux: { Control: 'Control' } } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const DisplayShortcut = <Msg>(h: Html.H<Msg>, { keys, platform = detectPlatform() }: { readonly keys: DisplayHotkey; readonly platform?: HotkeyPlatform | undefined }) =>
    decorate(h.kbd, 'shortcut').children(
        h.span.attrs({ 'aria-hidden': 'true', dir: 'ltr' }).children(formatForDisplay(keys, { platform })),
        h.span.attr('data-visually-hidden', '').children(formatForDisplay(keys, { platform, useSymbols: false, keyLabels: spokenLabels[platform], separatorToken: ' ', sequenceSeparator: ', ' })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { DisplayShortcut };
