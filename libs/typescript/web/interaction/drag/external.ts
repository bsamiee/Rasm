import { Array, Data, Effect, Equal, Option, Record, Schema, Stream, Struct } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { ClipboardItems } from '#/clipboard-items';
import { track } from '#/track';

// --- [VALUES] --------------------------------------------------------------------------

const allowed = { none: [], copy: ['copy'], copyLink: ['copy', 'link'], copyMove: ['copy', 'move'], link: ['link'], linkMove: ['link', 'move'], move: ['move'], all: ['copy', 'move', 'link'], uninitialized: ['copy', 'move', 'link'] } as const satisfies Record.ReadonlyRecord<
    DataTransfer['effectAllowed'],
    readonly DataTransfer['dropEffect'][]
>;

const untyped: ReadonlySet<string> = new Set(['', 'application/x-moz-file']);

// --- [TYPES] ---------------------------------------------------------------------------

const Operation = Schema.Literals(['copy', 'move', 'link']);

const Received = Schema.Struct({ items: Schema.Array(ClipboardItems.Item), files: Schema.Array(Schema.Struct({ file: Schema.instanceOf(File), path: Schema.String })), ...Struct.Record(['rejected', 'surplus', 'unreadable'], Schema.Array(Schema.String)) });

const Args = Schema.Struct({ accept: Schema.String.pipe(Schema.Array, Schema.optional), directories: Schema.optional(Schema.Boolean), multiple: Schema.optional(Schema.Boolean), operation: Schema.optional(Operation), disabled: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Targeted: { count: Schema.Option(Schema.Natural) }, Exited: {}, Received: Received.fields });

type Entry = Data.TaggedEnum<{ readonly Read: (typeof Received.Type)['files'][number]; readonly Rejected: { readonly path: string }; readonly Unreadable: { readonly path: string } }>;

type Report<Over, Dropped> = Data.TaggedEnum<{ readonly Over: { readonly over: Over }; readonly Exited: Record<never, never>; readonly Dropped: { readonly dropped: Dropped } }>;

interface Hover<Over> {
    readonly entered: readonly EventTarget[];
    readonly offer: Option.Option<Over>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const Entry = Data.taggedEnum<Entry>();

const matches = (accept: readonly string[], { name, type }: { readonly name: string; readonly type: string }): boolean =>
    accept.length === 0 ||
    accept
        .map((token) => token.trim().toLowerCase())
        .some((token) => {
            const [family, subtype] = token.split('/');
            return token.startsWith('.') ? name.toLowerCase().endsWith(token) : token === '*/*' || token === type || (subtype === '*' && type.startsWith(`${family}/`));
        });

const offers = ({ items, types }: DataTransfer, { accept = [], multiple = true }: Pick<typeof Args.Type, 'accept' | 'multiple'>): Option.Option<Option.Option<number>> => {
    const files = Array.fromIterable(items).filter(({ kind }) => kind === 'file');
    const isOpen = accept.some((token) => token.trim().startsWith('.'));
    const possible = files.filter(({ type }) => isOpen || untyped.has(type) || matches(accept, { name: '', type })).length;
    const isText = types.some((type) => accept.includes(type));
    const isUnseen = files.length === 0 && types.includes('Files');
    return Option.firstSomeOf([possible > 0 ? Option.some(Option.some(multiple ? possible : 1)) : Option.none(), isText || isUnseen ? Option.some(Option.none()) : Option.none()]);
};

// --- [READING]

const fromCallbacks = <A>(call: (resolve: (value: A) => void, reject: (cause: DOMException) => void) => void): Effect.Effect<A, DOMException> =>
    Effect.callback((resume) => {
        call(
            (value) => resume(Effect.succeed(value)),
            (cause) => resume(Effect.fail(cause)),
        );
    });

const children = (directory: FileSystemDirectoryEntry): Stream.Stream<FileSystemEntry, DOMException> =>
    Stream.suspend(() => {
        const reader = directory.createReader();
        return Stream.fromEffectRepeat(fromCallbacks<readonly FileSystemEntry[]>((resolve, reject) => reader.readEntries(resolve, reject))).pipe(Stream.takeWhile(Array.isReadonlyArrayNonEmpty), Stream.flattenIterable);
    });

const isFile = (entry: FileSystemEntry | File): entry is FileSystemFileEntry => !(entry instanceof File) && entry.isFile;

const isDirectory = (entry: FileSystemEntry | File): entry is FileSystemDirectoryEntry => !(entry instanceof File) && entry.isDirectory;

const read =
    (args: typeof Args.Type) =>
    (entry: FileSystemEntry | File): Stream.Stream<Entry> => {
        const path = entry instanceof File ? entry.name : entry.fullPath.slice(1);
        const classify = (file: File): Entry => (matches(args.accept ?? [], file) ? Entry.Read({ file, path }) : Entry.Rejected({ path }));
        const folder = isDirectory(entry) && args.directories === true ? Stream.flatMap(children(entry), read(args)) : Stream.succeed(Entry.Rejected({ path }));
        const inside = isFile(entry) ? Stream.map(Stream.fromEffect(fromCallbacks<File>((resolve, reject) => entry.file(resolve, reject))), classify) : folder;
        return (entry instanceof File ? Stream.succeed(classify(entry)) : inside).pipe(Stream.catch(() => Stream.succeed(Entry.Unreadable({ path }))));
    };

const take = (transfer: DataTransfer, args: typeof Args.Type): Effect.Effect<typeof Received.Type> => {
    const items = ClipboardItems.read(transfer).filter((item) => args.accept?.some((type) => type in item) === true);
    const sources = Array.fromIterable(transfer.items).flatMap((item) => {
        const entry = item.kind === 'file' ? item.webkitGetAsEntry() : null;
        return Array.fromNullishOr(entry?.isDirectory === true ? entry : item.getAsFile());
    });
    return Stream.fromIterable(sources).pipe(
        Stream.flatMap(read(args)),
        Stream.runCollect,
        Effect.map((entries) => {
            const readable = entries.filter(Entry.$is('Read'));
            const [files, surplus] = Array.splitAt(readable, args.multiple === false ? 1 : readable.length);
            const paths = (listed: readonly { readonly path: string }[]) => listed.map(({ path }) => path);
            return { items: files.length > 0 ? [] : items, files, rejected: paths(entries.filter(Entry.$is('Rejected'))), surplus: paths(surplus), unreadable: paths(entries.filter(Entry.$is('Unreadable'))) };
        }),
    );
};

// --- [DRAGGING]

const keepConnected = (entered: readonly EventTarget[]): readonly EventTarget[] => entered.filter((target) => target instanceof Node && target.isConnected);

const enterTarget = (entered: readonly EventTarget[], { target }: globalThis.Event): readonly EventTarget[] => [...keepConnected(entered), ...Array.fromNullishOr(target)];

const leaveTarget = (entered: readonly EventTarget[], { target }: globalThis.Event): readonly EventTarget[] => keepConnected(entered).filter((other) => other !== target);

const follow = <Context, Over, Dropped>(
    node: HTMLElement,
    { over, drop }: { readonly over: (event: DragEvent, transfer: DataTransfer, args: Context) => Option.Option<{ readonly over: Over; readonly operation: typeof Operation.Type }>; readonly drop: (event: DragEvent, transfer: DataTransfer, args: Context) => Option.Option<Dropped> },
    args: Context,
    changes?: Stream.Stream<Context>,
): Stream.Stream<Report<Over, Dropped>> => {
    const Reported = Data.taggedEnum<Report<Over, Dropped>>();
    const outside: Hover<Over> = { entered: [], offer: Option.none() };
    const listExits = ({ offer }: Hover<Over>) => (Option.isSome(offer) ? [Reported.Exited()] : []);
    const hover = ({ entered, offer }: Hover<Over>, event: DragEvent, now: Context) => {
        const next = Option.flatMap(Option.fromNullishOr(event.dataTransfer), (transfer) =>
            Option.map(over(event, transfer, now), (target) => {
                const operations = allowed[transfer.effectAllowed];
                Object.assign(transfer, { dropEffect: operations.find((operation) => operation === target.operation) ?? operations[0] ?? 'none' });
                return target.over;
            }),
        );
        const report = Option.match(next, { onNone: () => Reported.Exited(), onSome: (current) => Reported.Over({ over: current }) });
        return { state: { entered, offer: next }, emit: Equal.equals(next, offer) ? [] : [report], consume: Option.isSome(next) };
    };
    return track<Context, Hover<Over>, Report<Over, Dropped>>(
        {
            initial: outside,
            listeners: [
                [
                    node,
                    {
                        dragenter: (state, event, now) => hover({ ...state, entered: enterTarget(state.entered, event) }, event, now),
                        dragover: hover,
                        dragleave: (state, event) => {
                            const entered = leaveTarget(state.entered, event);
                            return state.entered.length === 0 ? undefined : { state: entered.length > 0 ? { ...state, entered } : outside, emit: entered.length > 0 ? [] : listExits(state) };
                        },
                        drop: (state, event, now) => {
                            const dropped = Option.flatMap(state.entered.length === 0 ? Option.none() : Option.fromNullishOr(event.dataTransfer), (transfer) => drop(event, transfer, now));
                            return { state: outside, emit: [...listExits(state), ...Option.toArray(Option.map(dropped, (content) => Reported.Dropped({ dropped: content })))], consume: Option.isSome(dropped) };
                        },
                    },
                ],
                [
                    node.ownerDocument.defaultView ?? globalThis.window,
                    Record.map({ dragenter: 0, dragover: 0, drop: 0 }, () => (state: Hover<Over>, event: DragEvent) => {
                        const isStray = !event.defaultPrevented && event.dataTransfer?.types.includes('Files') === true;
                        Object.assign((isStray ? event.dataTransfer : null) ?? {}, { dropEffect: 'none' });
                        return isStray ? { state, consume: true } : undefined;
                    }),
                ],
            ],
        },
        args,
        changes,
    );
};

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> =>
    follow<typeof Args.Type, Option.Option<number>, Effect.Effect<typeof Received.Type>>(
        node,
        { over: (_, transfer, now) => (now.disabled === true ? Option.none() : Option.map(offers(transfer, now), (count) => ({ over: count, operation: now.operation ?? 'copy' }))), drop: (_, transfer, now) => (now.disabled === true ? Option.none() : Option.some(take(transfer, now))) },
        args,
        changes,
    ).pipe(Stream.mapEffect(Data.taggedEnum<Report<Option.Option<number>, Effect.Effect<typeof Received.Type>>>().$match({ Over: ({ over }) => Effect.succeed(Event.Targeted({ count: over })), Exited: () => Effect.succeed(Event.Exited()), Dropped: ({ dropped }) => Effect.map(dropped, Event.Received) })));

const ExternalDrop = Object.assign(Mount.makeStream('ExternalDrop', { args: Args }, stream), { Args, Event, Operation, Received, stream, follow, enterTarget, leaveTarget, offers, take, matches });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExternalDrop };
