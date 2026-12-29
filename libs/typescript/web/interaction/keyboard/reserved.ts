import { areHotkeysEqual, detectPlatform, type Hotkey, type HotkeyPlatform } from '@tanstack/hotkeys';
import { Effect, MutableRef, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Command, Renderer } from 'effect/ui';

// --- [VALUES] --------------------------------------------------------------------------

const shared: readonly Hotkey[] = ['Mod+N', 'Mod+T', 'Mod+W'];

const reservedHotkeys = {
    chromium: {
        all: [...shared, 'Mod+Shift+N', 'Mod+Shift+T', 'Mod+Shift+W', 'Control+Tab', 'Control+Shift+Tab', 'Control+PageDown', 'Control+PageUp'],
        mac: ['Meta+Q', 'Shift+Meta+[BracketRight]', 'Shift+Meta+[BracketLeft]', 'Alt+Meta+ArrowRight', 'Alt+Meta+ArrowLeft'],
        windows: ['Control+F4', 'Alt+F4'],
        linux: ['Control+F4'],
    },
    gecko: { all: [...shared, 'Mod+Shift+W', 'Mod+Shift+P'], mac: ['Meta+Q', 'Alt+Meta+W'], windows: ['Control+Shift+Q'], linux: ['Control+Q'] },
    webkit: { all: [...shared, 'Mod+Q', 'Mod+R', 'Mod+L', 'Control+Tab', 'Control+Shift+Tab'], mac: [], windows: [], linux: [] },
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<'all' | HotkeyPlatform, readonly Hotkey[]>>;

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

const hotkeysOf = ({ engine = engineOf(navigator.vendor), platform = detectPlatform(), surface = 'tab' }: Place = {}): readonly Hotkey[] => {
    const tab: readonly Hotkey[] = [...reservedHotkeys[engine].all, ...reservedHotkeys[engine][platform]];
    const open = engine === 'chromium' ? { installed: [], fullscreen: tab.filter((key) => key === 'Meta+Q') } : { installed: tab, fullscreen: tab };
    return { tab, ...open, locked: [] }[surface];
};

const asks = (run: () => Promise<unknown>) => Effect.tryPromise({ try: run, catch: () => 'refused' as const });

const capture = (codes: readonly string[] | undefined) =>
    Effect.suspend(() => {
        const lock = Predicate.hasProperty(navigator, 'keyboard') && Predicate.hasProperty(navigator.keyboard, 'lock') ? navigator.keyboard.lock : undefined;
        return typeof lock === 'function' ? asks(() => Promise.try((): unknown => Reflect.apply(lock, Reflect.get(navigator, 'keyboard'), [codes]))) : Effect.fail('absent' as const);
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

const ReservedKeys = { Engine, Surface, Lock, engineOf, hotkeysOf, has: (hotkey: Hotkey, place: Place = {}): boolean => hotkeysOf(place).some((key) => areHotkeysEqual(key, hotkey, place.platform ?? detectPlatform())) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ReservedKeys };
