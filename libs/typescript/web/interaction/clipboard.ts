import { Array, Option, Record, Schema, type Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface HTMLElementEventMap {
        readonly beforecopy: ClipboardEvent;
        readonly beforecut: ClipboardEvent;
        readonly beforepaste: ClipboardEvent;
    }
}

const Item = Schema.Record(Schema.String, Schema.String);

const Args = Schema.Struct({ items: Schema.Array(Item), accepts: Schema.String.pipe(Schema.Array, Schema.optional), cuts: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Copied: {}, Cut: {}, Pasted: { items: Schema.Array(Item), files: Schema.Array(Schema.instanceOf(File)) } });

const Bundle = Item.pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundled = 'application/vnd.interaction.items+json';

const encode = Schema.encodeSync(Bundle);

const decode = Schema.decodeOption(Bundle);

const write = (data: DataTransfer, items: readonly (typeof Item.Type)[]): void => {
    Array.dedupe(items.flatMap(Record.keys)).forEach((type) => data.setData(type, items.flatMap((item) => Array.fromNullishOr(item[type])).join('\n')));
    data.setData(bundled, encode(items));
};

const read = (data: DataTransfer): readonly (typeof Item.Type)[] =>
    Option.getOrElse(decode(data.getData(bundled)), () => {
        const types = data.types.filter((type) => type !== 'Files');
        return types.length === 0 ? [] : [Record.fromIterableWith(types, (type) => [type, data.getData(type)])];
    });

const stream = (node: HTMLElement, args: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const { ownerDocument } = node;
    const ours = () => node.matches(':focus-within') && ownerDocument.activeElement?.matches(':read-write') !== true && ownerDocument.getSelection()?.isCollapsed !== false;
    const sends = ({ items, cuts }: typeof Args.Type, cut: boolean) => ours() && items.length > 0 && (!cut || cuts === true);
    const receives = ({ accepts }: typeof Args.Type) => ours() && accepts !== undefined;
    const offer = (takes: (args: typeof Args.Type) => boolean) => (state: null, _event: ClipboardEvent, now: typeof Args.Type) => (takes(now) ? { state, take: true } : undefined);
    const send =
        (cut: boolean) =>
        (state: null, { clipboardData }: ClipboardEvent, now: typeof Args.Type) =>
            Option.fromNullOr(sends(now, cut) ? clipboardData : null).pipe(
                Option.map((data) => {
                    write(data, now.items);
                    return { state, emit: [cut ? Event.Cut() : Event.Copied()], take: true };
                }),
                Option.getOrUndefined,
            );
    return track<typeof Args.Type, null, typeof Event.Type>(
        {
            initial: null,
            listeners: [
                [
                    ownerDocument,
                    {
                        copy: send(false),
                        cut: send(true),
                        paste: (state, { clipboardData }, now) =>
                            Option.fromNullOr(receives(now) ? clipboardData : null).pipe(
                                Option.map((data) => ({ items: read(data), files: Array.fromIterable(data.files) })),
                                Option.filter(({ items, files }) => files.length > 0 || items.some((item) => now.accepts?.some((type) => type in item) === true)),
                                Option.map((pasted) => ({ state, emit: [Event.Pasted(pasted)], take: true })),
                                Option.getOrUndefined,
                            ),
                        beforecopy: offer((now) => sends(now, false)),
                        beforecut: offer((now) => sends(now, true)),
                        beforepaste: offer(receives),
                    },
                ],
            ],
        },
        args,
        changes,
    );
};

const InteractionClipboard = Object.assign(Mount.makeStream('InteractionClipboard', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InteractionClipboard };
