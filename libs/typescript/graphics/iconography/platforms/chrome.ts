import { Array, Effect, Option, Order, Predicate, Record, Schema } from 'effect';
import type { Icon } from '#/icon';
import { Frame } from '#/rendition/frame';
import { Renderer } from '#/rendition/renderer';
import type { Theme } from '#/rendition/theme';

// --- [TYPES] ---------------------------------------------------------------------------

type Sizes = Readonly<Record<string, string>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHROME = { store: { size: 128, artwork: 96 }, unsized: 512 } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Entries = Schema.Array(Schema.Tuple([Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), Schema.NonEmptyString]));

class ChromeIcons extends Schema.Class<ChromeIcons, { readonly brand: unique symbol }>('ChromeIcons')({
    files: Schema.Record(Schema.NonEmptyString, Schema.Uint8Array),
}) {
    static readonly build = Effect.fn('ChromeIcons.build')(function* (icon: Icon, { theme, icons, action = {} }: { readonly theme: Theme; readonly icons: Sizes; readonly action?: string | Sizes | undefined }) {
        const renderer = yield* Renderer;
        const [listed, shown] = yield* Effect.all([decode(icons), decode(Predicate.isString(action) ? { [CHROME.unsized]: action } : action)]);
        const store = Array.findFirst(listed, ([size]) => size === CHROME.store.size);
        const fit = Frame.Fit.cases.Snapped.make({});
        const files = yield* Effect.forEach(
            Record.toEntries(Array.groupBy([...listed, ...shown], ([, path]) => path)),
            ([path, entries]) => {
                const size = Array.max(
                    Array.map(entries, ([width]) => width),
                    Order.Number,
                );
                const frame = Option.exists(store, ([, stored]) => stored === path) ? Frame.cases.OpticalPad.make({ width: CHROME.store.size, padding: (CHROME.store.size - CHROME.store.artwork) / 2 / CHROME.store.size, fit }) : Frame.square(icon.select(size), size, fit);
                return Effect.map(renderer.png(icon, { theme, frame }), (png) => [path, png] as const);
            },
            { concurrency: 'unbounded' },
        );
        return ChromeIcons.make({ files: Record.fromEntries(files) });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = (sizes: Sizes) => decodeEntries(Record.toEntries(sizes));

const decodeEntries = Schema.decodeEffect(Entries);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ChromeIcons };
