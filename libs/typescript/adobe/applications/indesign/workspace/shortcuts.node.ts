import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import type { Installation } from '@rasm/macos-automation/application/installation';
import { Array, Effect, FileSystem, Path, PathFilter, Predicate, Record, Result, Schema, SchemaGetter, Stream } from 'effect';
import { Xml } from 'effect/encoding';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SETS = { folder: ['Presets', 'InDesign Shortcut Sets'], set: 'Default.indk', context: 'DefaultContext' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeShortcuts = Schema.decodeUnknownEffect(
    Schema.Array(
        Schema.Struct({
            'action-id': Schema.Struct({
                attributes: Schema.Struct({
                    value: Schema.TemplateLiteralParser([Schema.FiniteFromString, ' + ', Schema.FiniteFromString]).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(([area, , offset]: readonly [number, ' + ', number]) => `${area + offset}`), encode: SchemaGetter.forbiddenEncoding })),
                }),
            }),
            context: Schema.Struct({ children: Schema.Tuple([Schema.String]) }),
            string: Schema.Struct({ children: Schema.Tuple([ShortcutNotation]) }),
        }),
    ),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInDesignShortcuts = Effect.fnUntraced(function* (product: Pick<Installation, 'url'>) {
    const [path, files] = yield* Effect.all([Path.Path, FileSystem.FileSystem]);
    const root = path.join(path.dirname(yield* path.fromFileUrl(product.url)), ...SETS.folder);
    const sets = yield* files.glob(PathFilter.select(`*/${SETS.set}`, { dot: true }), { root });
    const listed = yield* Effect.forEach(sets, (file) => files.stream(path.join(root, file)).pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements(['shortcut-set', 'shortcut'])), Stream.runCollect));
    const fields = Array.map(Array.flatten(listed), ({ children }) => Record.fromEntries(Array.filterMap(children, (child) => (Predicate.isString(child) ? Result.failVoid : Result.succeed([child.name, child] as const)))));
    const decoded = yield* decodeShortcuts(fields);
    return {
        rows: Array.filterMap(decoded, ({ 'action-id': { attributes }, context, string }) => (context.children[0] === SETS.context ? Result.succeed([attributes.value, { shortcut: string.children[0] }] as const) : Result.failVoid)),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { readInDesignShortcuts };
