import { Array, Data, Effect, Equal, Option, Predicate, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

const DroppedFile = Schema.Struct({ file: Schema.instanceOf(File), path: Schema.String });

const Args = Schema.Struct({ accept: Schema.String.pipe(Schema.Array, Schema.optional), directories: Schema.optional(Schema.Boolean), multiple: Schema.optional(Schema.Boolean), effect: Schema.optional(Schema.Literals(['copy', 'move', 'link'])), disabled: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Targeted: { count: Schema.Option(Schema.Natural) }, Left: {}, Dropped: { files: Schema.Array(DroppedFile), ...Struct.Record(['refused', 'surplus', 'unreadable'], Schema.Array(Schema.String)) } });

type Found = Data.TaggedEnum<{ readonly Read: typeof DroppedFile.Type; readonly Refused: { readonly path: string }; readonly Unreadable: { readonly path: string } }>;

interface Over {
    readonly depth: number;
    readonly shown: Option.Option<Option.Option<number>>;
}

interface Held {
    readonly held: readonly (FileSystemEntry | File)[];
    readonly args: typeof Args.Type;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const Found = Data.taggedEnum<Found>();

const away: Over = { depth: 0, shown: Option.none() };

const accepts = (accept: readonly string[], { name, type }: { readonly name: string; readonly type: string }): boolean =>
    accept.length === 0 ||
    accept
        .map((token) => token.trim().toLowerCase())
        .some((token) => {
            const [family, subtype] = token.split('/');
            return token.startsWith('.') ? name.toLowerCase().endsWith(token) : token === '*/*' || token === type || (subtype === '*' && type.startsWith(`${family}/`));
        });

// --- [READING]

const called = <A>(call: (resolve: (value: A) => void, reject: (cause: DOMException) => void) => void): Effect.Effect<A, DOMException> =>
    Effect.callback((resume) => {
        call(
            (value) => resume(Effect.succeed(value)),
            (cause) => resume(Effect.fail(cause)),
        );
    });

const children = (directory: FileSystemDirectoryEntry): Stream.Stream<FileSystemEntry, DOMException> =>
    Stream.suspend(() => {
        const reader = directory.createReader();
        return Stream.fromEffectRepeat(called<readonly FileSystemEntry[]>((resolve, reject) => reader.readEntries(resolve, reject))).pipe(Stream.takeWhile(Array.isReadonlyArrayNonEmpty), Stream.flattenIterable);
    });

const isFile = (held: FileSystemEntry | File): held is FileSystemFileEntry => !(held instanceof File) && held.isFile;

const isFolder = (held: FileSystemEntry | File): held is FileSystemDirectoryEntry => !(held instanceof File) && held.isDirectory;

const read =
    (args: typeof Args.Type) =>
    (held: FileSystemEntry | File): Stream.Stream<Found> => {
        const path = held instanceof File ? held.name : held.fullPath.slice(1);
        const sort = (file: File): Found => (accepts(args.accept ?? [], file) ? Found.Read({ file, path }) : Found.Refused({ path }));
        const folder = isFolder(held) && args.directories === true ? Stream.flatMap(children(held), read(args)) : Stream.succeed(Found.Refused({ path }));
        const entry = isFile(held) ? Stream.map(Stream.fromEffect(called<File>((resolve, reject) => held.file(resolve, reject))), sort) : folder;
        return (held instanceof File ? Stream.succeed(sort(held)) : entry).pipe(Stream.catch(() => Stream.succeed(Found.Unreadable({ path }))));
    };

const collect = ({ held, args }: Held) =>
    Stream.fromIterable(held).pipe(
        Stream.flatMap(read(args)),
        Stream.runCollect,
        Effect.map((found) => {
            const readable = found.filter(Found.$is('Read'));
            const [files, surplus] = Array.splitAt(readable, args.multiple === false ? 1 : readable.length);
            const paths = (entries: readonly { readonly path: string }[]) => entries.map(({ path }) => path);
            return Event.Dropped({ files, refused: paths(found.filter(Found.$is('Refused'))), surplus: paths(surplus), unreadable: paths(found.filter(Found.$is('Unreadable'))) });
        }),
    );

// --- [DRAGGING]

const likely = ({ items }: DataTransfer, { accept = [], multiple = true }: typeof Args.Type): Option.Option<number> => {
    const files = Array.fromIterable(items).filter(({ kind }) => kind === 'file');
    const types = accept.filter((token) => !token.trim().startsWith('.'));
    const possible = files.filter(({ type }) => type === '' || type === 'application/x-moz-file' || types.length < accept.length || accepts(types, { name: '', type }));
    return files.length === 0 ? Option.none() : Option.some(multiple ? possible.length : Math.min(possible.length, 1));
};

const hover = ({ depth, shown }: Over, transfer: DataTransfer, args: typeof Args.Type) => {
    const count = likely(transfer, args);
    const next = args.disabled === true || Option.contains(count, 0) ? Option.none<Option.Option<number>>() : Option.some(count);
    const told = Option.match(next, { onNone: () => Event.Left(), onSome: (possible) => Event.Targeted({ count: possible }) });
    Object.assign(transfer, { dropEffect: Option.isSome(next) ? (args.effect ?? 'copy') : 'none' });
    return { state: { depth, shown: next }, emit: Equal.equals(next, shown) ? [] : [told], consume: true };
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const left = ({ shown }: Over) => (Option.isSome(shown) ? [Event.Left()] : []);
    const files = ({ dataTransfer }: DragEvent) => (dataTransfer?.types.includes('Files') === true ? dataTransfer : undefined);
    return track<typeof Args.Type, Over, typeof Event.Type | Held>(
        {
            initial: away,
            listeners: [
                [
                    node,
                    {
                        dragenter: (over, event, now) => {
                            const transfer = files(event);
                            return transfer && hover({ ...over, depth: over.depth + 1 }, transfer, now);
                        },
                        dragover: (over, event, now) => {
                            const transfer = files(event);
                            return transfer && hover(over, transfer, now);
                        },
                        dragleave: (over, event) => {
                            const ended = over.depth > 1 ? { state: { ...over, depth: over.depth - 1 } } : { state: away, emit: left(over) };
                            return files(event) && ended;
                        },
                        drop: (over, event, now) => {
                            const transfer = files(event);
                            const held = Array.fromIterable(transfer?.items ?? []).flatMap((item) =>
                                item.kind === 'file'
                                    ? Array.fromNullishOr(
                                          Option.fromNullOr(item.webkitGetAsEntry()).pipe(
                                              Option.filter(({ isDirectory }) => isDirectory),
                                              Option.getOrElse(() => item.getAsFile()),
                                          ),
                                      )
                                    : [],
                            );
                            return transfer && { state: away, emit: [...left(over), ...(now.disabled === true ? [] : [{ held, args: now }])], consume: true };
                        },
                    },
                ],
            ],
        },
        args,
        changes,
    ).pipe(Stream.mapEffect((event) => (Predicate.hasProperty(event, 'held') ? collect(event) : Effect.succeed(event))));
};

const FileDropTarget = Object.assign(Mount.makeStream('FileDropTarget', { args: Args }, stream), { Args, Event, stream, accepts });

// --- [EXPORTS] -------------------------------------------------------------------------

export { FileDropTarget };
