import process from 'node:process';
import type { OpenTui, OpenTuiKeyboard } from '@effect/ui-opentui';
import { Array, Match, Option, Record, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { TuiTokens } from '#/theme/tokens';

// --- [TYPES] ---------------------------------------------------------------------------

type KeyPlatform = 'darwin' | 'other';
type StatusActivity = typeof StatusActivity.Type;

interface ShortcutHint<Msg> extends OpenTuiKeyboard.Shortcut<Msg> {
    readonly label: string;
    readonly hidden?: boolean | undefined;
}

interface KeyHint {
    readonly keys: string;
    readonly label: string;
}

interface StatusBarOptions<Msg> {
    readonly mode: string;
    readonly route?: string | undefined;
    readonly hints?: readonly KeyHint[] | undefined;
    readonly shortcuts?: readonly ShortcutHint<Msg>[] | undefined;
    readonly activity?: StatusActivity | undefined;
    readonly detail?: string | undefined;
    readonly tokens?: TuiTokens | undefined;
    readonly platform?: KeyPlatform | undefined;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const KEY_LABELS: Record.ReadonlyRecord<string, string> = {
    return: '⏎',
    enter: '⏎',
    escape: 'Esc',
    tab: 'Tab',
    space: 'Space',
    backspace: '⌫',
    delete: 'Del',
    up: '↑',
    down: '↓',
    left: '←',
    right: '→',
    pageup: 'PgUp',
    pagedown: 'PgDn',
    home: 'Home',
    end: 'End',
};

const MODIFIER_PREFIXES: Record.ReadonlyRecord<KeyPlatform, { readonly mod: string; readonly meta: string; readonly option: string }> = {
    darwin: { mod: '⌘', meta: '⌘', option: '⌥' },
    other: { mod: 'Ctrl+', meta: 'Meta+', option: 'Alt+' },
};

// --- [MODELS] --------------------------------------------------------------------------

const StatusActivity = UiSchema.TaggedEnum({
    Idle: {},
    Busy: {
        label: Schema.String,
        count: Schema.optionalKey(Schema.Int),
    },
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const currentPlatform = (): KeyPlatform => (process.platform === 'darwin' ? 'darwin' : 'other');

const formatKeyName = (key: string): string => Option.getOrElse(Record.get(KEY_LABELS, key.toLowerCase()), () => (key.length === 1 ? key : key.toUpperCase()));

const formatShortcut = <Msg>(shortcut: OpenTuiKeyboard.Shortcut<Msg>, platform: KeyPlatform = currentPlatform()): string => {
    const prefixes = MODIFIER_PREFIXES[platform];
    const modPrefix = shortcut.mod === true ? prefixes.mod : undefined;
    const ctrlPrefix = shortcut.mod !== true && shortcut.ctrl === true ? 'Ctrl+' : undefined;
    const metaPrefix = shortcut.mod !== true && shortcut.meta === true ? prefixes.meta : undefined;
    const optionPrefix = shortcut.option === true ? prefixes.option : undefined;
    const shiftPrefix = shortcut.shift === true ? 'Shift+' : undefined;
    const base = formatKeyName(shortcut.key);
    const keyDisplay = shortcut.mod === true || shortcut.ctrl === true || shortcut.meta === true ? base.toUpperCase() : base;
    return [modPrefix, ctrlPrefix, metaPrefix, optionPrefix, shiftPrefix, keyDisplay].filter((part) => part !== undefined).join('');
};

const hintsFrom = <Msg>(shortcuts: readonly ShortcutHint<Msg>[], platform: KeyPlatform = currentPlatform()): readonly KeyHint[] => {
    const grouped = new Map<string, string[]>();
    for (const shortcut of shortcuts.filter((item) => item.hidden !== true)) {
        const formatted = formatShortcut(shortcut, platform);
        const existing = grouped.getOrInsertComputed(shortcut.label, () => []);
        if (!existing.includes(formatted)) {
            existing.push(formatted);
        }
    }
    return Iterator.from(grouped.entries())
        .map(([label, keys]) => ({ keys: keys.join('/'), label }))
        .toArray();
};

const formatActivity = (activity: StatusActivity, indicator: string): Option.Option<string> =>
    StatusActivity.match(activity, {
        Idle: () => Option.none<string>(),
        Busy: ({ label, count }) => Option.some(count === undefined ? `${indicator} ${label}` : `${indicator} ${label} (${count})`),
    });

const view = <Msg>(h: OpenTui.H<Msg>, options: StatusBarOptions<Msg>) => {
    const tokens = options.tokens ?? TuiTokens.dark;
    const hints = options.hints ?? (options.shortcuts === undefined ? [] : hintsFrom(options.shortcuts, options.platform));
    const activity = options.activity ?? StatusActivity.Idle();
    const activityText = formatActivity(activity, tokens.chrome.activeIndicator);
    const barBackground = tokens.surface.elevated;
    return h.box
        .style({
            width: '100%',
            height: 1,
            flexDirection: 'row',
            justifyContent: 'space-between',
            alignItems: 'center',
            paddingX: 1,
            ...(barBackground === undefined ? undefined : { backgroundColor: barBackground }),
        })
        .children(
            h.box.style({ flexDirection: 'row', gap: 1 }).children(h.text.style(tokens.textStyle('accent', { bold: true })).children(`[${options.mode}]`), options.route !== undefined && h.text.style(tokens.textStyle('secondary')).children(options.route)),
            Array.isReadonlyArrayNonEmpty(hints) &&
                h.box.style({ flexDirection: 'row', gap: 2 }).children(
                    hints.map((hint) =>
                        h.text
                            .key(`hint-${hint.keys}-${hint.label}`)
                            .style(tokens.textStyle('muted'))
                            .children(h.span.style(tokens.textStyle('primary', { bold: true })).children(hint.keys), ` ${hint.label}`),
                    ),
                ),
            Match.value({ activity: Option.getOrUndefined(activityText), detail: options.detail }).pipe(
                Match.when({ activity: Match.defined }, ({ activity: text }) => h.text.style(tokens.textStyle('warning', { bold: true })).children(text)),
                Match.when({ detail: Match.defined }, ({ detail }) => h.text.style(tokens.textStyle('muted')).children(detail)),
                Match.orElse(() => false as const),
            ),
        );
};

const StatusBar = {
    Activity: StatusActivity,
    formatShortcut,
    hintsFrom,
    view,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { StatusBar, StatusActivity, type KeyHint, type KeyPlatform, type ShortcutHint, type StatusBarOptions };
