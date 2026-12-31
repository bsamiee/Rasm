import { areHotkeysEqual, detectPlatform, type Hotkey, type HotkeyChord, type HotkeyPlatform, matchesKeyboardEvent } from '@tanstack/hotkeys';
import { Array, Effect, MutableRef, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Command, Renderer } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const shared: readonly HotkeyChord[] = ['Mod+N', 'Mod+T', 'Mod+W'];

const quit: readonly HotkeyChord[] = ['Meta+Q'];

const reservedHotkeys = {
    chromium: {
        all: [...shared, 'Mod+Shift+N', 'Mod+Shift+T', 'Mod+Shift+W', 'Control+Tab', 'Control+Shift+Tab', 'Control+PageDown', 'Control+PageUp'],
        mac: [...quit, 'Shift+Meta+[BracketRight]', 'Shift+Meta+[BracketLeft]', 'Alt+Meta+ArrowRight', 'Alt+Meta+ArrowLeft'],
        windows: ['Control+F4', 'Alt+F4'],
        linux: ['Control+F4'],
    },
    gecko: { all: [...shared, 'Mod+Shift+W', 'Mod+Shift+P'], mac: [...quit, 'Alt+Meta+W'], windows: ['Control+Shift+Q'], linux: ['Control+Q'] },
    webkit: { all: [...shared, 'Mod+Q', 'Mod+R', 'Mod+L', 'Control+Tab', 'Control+Shift+Tab'], mac: [], windows: [], linux: [] },
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<'all' | HotkeyPlatform, readonly HotkeyChord[]>>;

// --- [TYPES] ---------------------------------------------------------------------------

const Engine = Schema.Literals(Struct.keys(reservedHotkeys));

const Surface = Schema.Literals(['tab', 'installed', 'fullscreen', 'locked']);

interface Place {
    readonly engine?: typeof Engine.Type;
    readonly platform?: HotkeyPlatform;
    readonly surface?: typeof Surface.Type;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const engineOf = (vendor: string): typeof Engine.Type => Option.getOrElse(Record.get<string, typeof Engine.Type>({ '': 'gecko', 'Apple Computer, Inc.': 'webkit' }, vendor), () => 'chromium');

const hotkeysOf = ({ engine = engineOf(navigator.vendor), platform = detectPlatform(), surface = 'tab' }: Place = {}): readonly HotkeyChord[] => {
    const tab = [...reservedHotkeys[engine].all, ...reservedHotkeys[engine][platform]];
    const open = engine === 'chromium' ? { installed: [], fullscreen: platform === 'mac' ? quit : [] } : { installed: tab, fullscreen: tab };
    return { tab, ...open, locked: [] }[surface];
};

const matchesStep = (reserved: HotkeyChord, step: HotkeyChord, platform: HotkeyPlatform, event: KeyboardEvent | undefined) => areHotkeysEqual(reserved, step, platform) || (event !== undefined && matchesKeyboardEvent(event, reserved, platform));

const asks = (run: () => Promise<unknown>) => Effect.tryPromise({ try: run, catch: () => 'refused' as const });

const capture = (codes: readonly string[] | undefined) =>
    Effect.suspend(() => {
        const keyboard = Predicate.hasProperty(navigator, 'keyboard') ? navigator.keyboard : undefined;
        const lock = Predicate.hasProperty(keyboard, 'lock') ? keyboard.lock : undefined;
        return Predicate.isFunction(lock) ? asks(() => Promise.try((): unknown => Reflect.apply(lock, keyboard, [codes]))) : Effect.fail('absent' as const);
    });

const Lock = Command.make(
    'ReservedKeys.Lock',
    { args: { ref: Renderer.Ref, codes: Schema.optional(Schema.Array(Schema.String)) } },
    Effect.fnUntraced(function* ({ ref, codes }) {
        const target = yield* Renderer.Refs.use((refs) => refs.lookup(ref));
        const understood = MutableRef.make(false);
        const options: FullscreenOptions = {
            get keyboardLock() {
                MutableRef.set(understood, true);
                return 'browser' as const;
            },
        };
        const isFullscreen = yield* Option.filter(target, (node) => node instanceof HTMLElement).pipe(
            Effect.fromOption,
            Effect.flatMap((element) => asks(() => element.requestFullscreen(options))),
            Effect.isSuccess,
        );
        const isCaptured = isFullscreen && (yield* Effect.isSuccess(capture(codes)));
        const surface = isCaptured || MutableRef.get(understood) ? ('locked' as const) : ('fullscreen' as const);
        return isFullscreen ? surface : ('refused' as const);
    }),
);

const ReservedKeys = {
    Engine,
    Surface,
    Lock,
    engineOf,
    hotkeysOf,
    matches: (reserved: Hotkey, keys: Hotkey, platform: HotkeyPlatform, events: readonly KeyboardEvent[]): boolean => {
        const steps = Array.ensure(keys);
        const blocked = Array.ensure(reserved);
        return blocked.length === steps.length && blocked.every((chord, index) => matchesStep(chord, Array.getUnsafe(steps, index), platform, events[index]));
    },
    has: (keys: Hotkey, place: Place = {}, events: readonly KeyboardEvent[] = []): boolean => {
        const platform = place.platform ?? detectPlatform();
        const blocked = hotkeysOf({ ...place, platform });
        return Array.ensure(keys).some((step, index) => blocked.some((chord) => matchesStep(chord, step, platform, events[index])));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReservedKeys };
