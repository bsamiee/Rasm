import { Array, Effect, Number, Predicate, Record, Schema, Struct } from 'effect';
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
    const requests = Array.groupBy([...store.map(([size, path]) => ({ size, path, use: 'store' as const })), ...shown.map(([size, path]) => ({ size, path, use: 'action' as const }))], Struct.get('path'));
    return yield* Effect.all(
        Record.map(requests, (sharing) => renderer.png(icon, { theme, frame: frame(Number.ReducerMax.combineAll(sharing.map(Struct.get('size'))), Array.headNonEmpty(sharing).use) })),
        { concurrency: 'unbounded' },
    );
});

const framed = (width: number, use: 'action' | 'store'): Frame => (use === 'store' && width === STORE.width ? Frame.cases.OpticalPad.make({ ...STORE, snap: { minimum: 1 } }) : Frame.cases.Square.make({ width, snap: { minimum: 1 } }));

const decodeSizes = Schema.decodeEffect(Schema.Array(Schema.Tuple([Schema.FiniteFromString.check(Schema.isInt(), Schema.isGreaterThan(0)), Schema.NonEmptyString])));

// --- [EXPORTS] -------------------------------------------------------------------------

export { chromeIcons };
