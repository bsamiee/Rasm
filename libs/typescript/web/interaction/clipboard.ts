import { Array, Option, Schema, type Stream } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { ClipboardItems } from '#/clipboard-items';
import { track } from '#/track';

// --- [TYPES] ---------------------------------------------------------------------------

declare global {
    interface HTMLElementEventMap {
        readonly beforecopy: ClipboardEvent;
        readonly beforecut: ClipboardEvent;
        readonly beforepaste: ClipboardEvent;
    }
}

const Args = Schema.Struct({ items: Schema.Array(ClipboardItems.Item), accept: Schema.String.pipe(Schema.Array, Schema.optional), allowCut: Schema.optional(Schema.Boolean) });

const Event = UiSchema.TaggedEnum({ Copied: {}, Cut: {}, Pasted: { items: Schema.Array(ClipboardItems.Item), files: Schema.Array(Schema.instanceOf(File)) } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const stream = (node: HTMLElement, initialArgs: typeof Args.Type, changes?: Stream.Stream<typeof Args.Type>): Stream.Stream<typeof Event.Type> => {
    const { ownerDocument } = node;
    const isActive = () => node.matches(':focus-within') && ownerDocument.activeElement?.matches(':read-write') !== true && ownerDocument.getSelection()?.isCollapsed !== false;
    const canCopy = ({ items, allowCut }: typeof Args.Type, cut: boolean) => isActive() && items.length > 0 && (!cut || allowCut === true);
    const canPaste = ({ accept }: typeof Args.Type) => isActive() && accept !== undefined;
    const enable = (test: (args: typeof Args.Type) => boolean) => (state: null, _event: ClipboardEvent, args: typeof Args.Type) => (test(args) ? { state, consume: true } : undefined);
    const send =
        (cut: boolean) =>
        (state: null, { clipboardData }: ClipboardEvent, args: typeof Args.Type) =>
            Option.fromNullOr(canCopy(args, cut) ? clipboardData : null).pipe(
                Option.map((data) => {
                    ClipboardItems.write(data, args.items);
                    return { state, emit: [cut ? Event.Cut() : Event.Copied()], consume: true };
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
                        paste: (state, { clipboardData }, args) =>
                            Option.fromNullOr(canPaste(args) ? clipboardData : null).pipe(
                                Option.map((data) => ({ items: ClipboardItems.read(data), files: Array.fromIterable(data.files) })),
                                Option.filter(({ items, files }) => files.length > 0 || items.some((item) => args.accept?.some((type) => type in item) === true)),
                                Option.map((pasted) => ({ state, emit: [Event.Pasted(pasted)], consume: true })),
                                Option.getOrUndefined,
                            ),
                        beforecopy: enable((args) => canCopy(args, false)),
                        beforecut: enable((args) => canCopy(args, true)),
                        beforepaste: enable(canPaste),
                    },
                ],
            ],
        },
        initialArgs,
        changes,
    );
};

const InteractionClipboard = Object.assign(Mount.makeStream('InteractionClipboard', { args: Args }, stream), { Args, Event, stream });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InteractionClipboard };
