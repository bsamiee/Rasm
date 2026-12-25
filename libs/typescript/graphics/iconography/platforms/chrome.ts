import { Array, Effect, Order, Predicate, Record, Schema } from 'effect';
import type { IconFamily } from '#/family';
import { Frame } from '#/rendering/frame';
import { Renderer } from '#/rendering/renderer';
import type { IconTheme } from '#/rendering/theme';

// --- [VALUES] --------------------------------------------------------------------------

const STORE = { width: 128, padding: 1 / 8 } as const;
const UNSIZED = 512;

// --- [TYPES] ---------------------------------------------------------------------------

type Sizes = Readonly<Record<string, string>>;

// --- [OPERATIONS] ----------------------------------------------------------------------

const chromeIcons = Effect.fn('chromeIcons')(function* (icon: IconFamily, { theme, icons, action = {}, frame = framed }: { readonly theme: IconTheme; readonly icons: Sizes; readonly action?: string | Sizes | undefined; readonly frame?: (size: number, use: 'action' | 'store') => Frame }) {
    const renderer = yield* Renderer;
    const { store, shown } = yield* Effect.all({ store: decodeSizes(Record.toEntries(icons)), shown: decodeSizes(Record.toEntries(Predicate.isString(action) ? { [UNSIZED]: action } : action)) });
    const listed = new Set(store.map(([, path]) => path));
    return yield* Effect.all(
        Record.map(
            Array.groupBy([...store, ...shown], ([, path]) => path),
            (entries, path) =>
                renderer.png(icon, {
                    theme,
                    frame: frame(
                        Array.max(
                            Array.map(entries, ([size]) => size),
                            Order.Number,
                        ),
                        listed.has(path) ? 'store' : 'action',
                    ),
                }),
        ),
        { concurrency: 'unbounded' },
    );
});

const framed = (width: number, use: 'action' | 'store'): Frame => (use === 'store' && width === STORE.width ? Frame.cases.OpticalPad.make({ ...STORE, snap: { minimum: 1 } }) : Frame.cases.PixelGrid.make({ width, snap: { minimum: 1 } }));

const decodeSizes = Schema.decodeEffect(Schema.Array(Schema.Tuple([Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), Schema.NonEmptyString])));

// --- [EXPORTS] -------------------------------------------------------------------------

export { chromeIcons };
