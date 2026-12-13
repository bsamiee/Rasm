import { Array, Context, Effect, Layer, Option, Record, Ref, Stream } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ASCII_LAYOUT: ReadonlyMap<string, string> = new Map([
    ...Array.makeBy(26, (offset) => [`Key${String.fromCharCode(65 + offset)}`, String.fromCharCode(97 + offset)] as const),
    ...Array.makeBy(10, (digit) => [`Digit${digit}`, `${digit}`] as const),
    ...Record.toEntries({ Minus: '-', Equal: '=', BracketLeft: '[', BracketRight: ']', Backslash: '\\', Semicolon: ';', Quote: "'", Backquote: '`', Comma: ',', Period: '.', Slash: '/', Space: ' ' }),
]);

// --- [SERVICES] ------------------------------------------------------------------------

const readKeyboardMap = (keyboard: Keyboard): Effect.Effect<ReadonlyMap<string, string>> => Effect.tryPromise({ try: () => keyboard.getLayoutMap().then((resolved): ReadonlyMap<string, string> => resolved), catch: () => 'unavailable' as const }).pipe(Effect.orElseSucceed(() => ASCII_LAYOUT));

class KeyboardLayout extends Context.Service<KeyboardLayout, { readonly map: Effect.Effect<ReadonlyMap<string, string>>; readonly character: (code: string) => Effect.Effect<Option.Option<string>> }>()('@rasm/web-ui/interaction/keyboard-layout/KeyboardLayout') {
    static readonly ascii: ReadonlyMap<string, string> = ASCII_LAYOUT;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

const keyboardLayoutFromMap = (entries: ReadonlyMap<string, string>): Layer.Layer<KeyboardLayout> => Layer.succeed(KeyboardLayout, { map: Effect.succeed(entries), character: (code) => Effect.succeed(Option.fromUndefinedOr(entries.get(code) ?? ASCII_LAYOUT.get(code))) });

const browserKeyboardLayout: Layer.Layer<KeyboardLayout> = Layer.effect(
    KeyboardLayout,
    Effect.gen(function* () {
        const cached = yield* Ref.make<ReadonlyMap<string, string>>(ASCII_LAYOUT);
        const keyboard = Option.fromNullishOr(typeof navigator === 'undefined' ? undefined : navigator.keyboard);
        yield* Option.match(keyboard, {
            onNone: () => Effect.void,
            onSome: Effect.fnUntraced(function* (host) {
                yield* Ref.set(cached, yield* readKeyboardMap(host));
                yield* Stream.fromEventListener(host, 'layoutchange').pipe(
                    Stream.runForEach(() => Effect.flatMap(readKeyboardMap(host), (next) => Ref.set(cached, next))),
                    Effect.forkScoped,
                );
                yield* Effect.yieldNow;
            }),
        });
        const map = Ref.get(cached);
        return { map, character: (code) => Effect.map(map, (resolved) => Option.fromUndefinedOr(resolved.get(code) ?? ASCII_LAYOUT.get(code))) };
    }),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { browserKeyboardLayout, KeyboardLayout, keyboardLayoutFromMap };
