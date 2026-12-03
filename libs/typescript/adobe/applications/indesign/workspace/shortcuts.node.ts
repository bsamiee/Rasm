import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import type { ApplicationEntry } from '@rasm/macos-automation/application/catalog';
import type { ToolDeclaration } from '@rasm/macos-automation/interface/description';
import { Array, Effect, FileSystem, type HashMap, Path, PathFilter, Predicate, Record, Result, Schema, SchemaGetter, Stream } from 'effect';
import { Xml } from 'effect/encoding';

// --- [TYPES] ---------------------------------------------------------------------------

type Row = readonly [key: string, tool: HashMap.HashMap.Value<ToolDeclaration['tools']>];

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETS = { folder: ['Presets', 'InDesign Shortcut Sets'], set: 'Default.indk', context: 'DefaultContext' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const ShortcutSet = Schema.Array(
    Schema.Struct({
        'action-id': Schema.Struct({
            attributes: Schema.Struct({
                value: Schema.TemplateLiteralParser([Schema.FiniteFromString, ' + ', Schema.FiniteFromString]).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(([area, , offset]: readonly [number, ' + ', number]) => `${area + offset}`), encode: SchemaGetter.forbiddenEncoding })),
            }),
        }),
        context: Schema.Struct({ children: Schema.Tuple([Schema.String]) }),
        string: Schema.Struct({ children: Schema.Tuple([ShortcutNotation]) }),
    }),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readShortcuts = Effect.fnUntraced(function* (product: Pick<ApplicationEntry, 'url'>) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const root = path.join(path.dirname(yield* path.fromFileUrl(product.url)), ...SETS.folder);
    const sets = yield* files.glob(PathFilter.select(`*/${SETS.set}`, { dot: true }), { root });
    const listed = yield* Effect.forEach(sets, (file) => files.stream(path.join(root, file)).pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements(['shortcut-set', 'shortcut'])), Stream.runCollect));
    const fields = Array.map(Array.flatten(listed), ({ children }) => Record.fromEntries(Array.filterMap(children, (child) => (Predicate.isString(child) ? Result.failVoid : Result.succeed([child.name, child] as const)))));
    const decoded = yield* Schema.decodeUnknownEffect(ShortcutSet)(fields);
    return {
        rows: Array.filterMap(decoded, ({ 'action-id': { attributes }, context, string }) => (context.children[0] === SETS.context ? Result.succeed<Row>([attributes.value, { shortcut: string.children[0] }]) : Result.failVoid)),
        toolbar: Array.empty<readonly string[]>(),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readShortcuts };
