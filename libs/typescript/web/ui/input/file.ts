import { Format } from '@rasm/intl/format';
import { translate } from '@rasm/intl/translate';
import { ExternalDrop } from '@rasm/web-interaction/drag/external';
import { Array, ByteSize, Effect, Predicate, Schema, Stream } from 'effect';
import { Command, type Component, Mount, UiSchema, type View } from 'effect/ui';
import { Html, HtmlCommand, HtmlFiles } from 'effect/ui/html';
import { FileText, RotateCw, X } from 'lucide';
import { decorate } from '#/decorate';
import { Icon } from '#/display/icon';
import { ListItem } from '#/display/list-item';
import { InputField } from '#/input/field';
import { LocaleProvider } from '#/localization';

// --- [VALUES] --------------------------------------------------------------------------

const texts = translate(
    'en',
    {
        choose: (many: boolean): string => (many ? 'Choose files' : 'Choose a file'),
        hint: (many: boolean): string => (many ? 'or drop them here' : 'or drop it here'),
        size: (limit: string) => `Up to ${limit} each`,
        count: (limit: number, format: Format) => `At most ${format.count(limit, { one: 'file', other: 'files' })}`,
        remove: (name: string) => `Remove ${name}`,
        retry: (name: string) => `Try ${name} again`,
        progress: (name: string) => `Upload of ${name}`,
        type: (name: string) => `${name}: this kind of file is not accepted`,
        large: (name: string) => `${name}: the file is too large`,
        surplus: (name: string) => `${name}: there is no room for more files`,
        unreadable: (name: string) => `${name}: the file could not be read`,
    },
    {
        ar: {
            choose: (many) => (many ? 'اختر ملفات' : 'اختر ملفًا'),
            hint: (many) => (many ? 'أو أفلتها هنا' : 'أو أفلته هنا'),
            size: (limit) => `حتى ${limit} لكل ملف`,
            count: (limit, format) => `عدد الملفات الأقصى: ${format.number(limit)}`,
            remove: (name) => `إزالة ${name}`,
            retry: (name) => `إعادة محاولة ${name}`,
            progress: (name) => `رفع ${name}`,
            type: (name) => `${name}: هذا النوع من الملفات غير مقبول`,
            large: (name) => `${name}: الملف كبير جدًا`,
            surplus: (name) => `${name}: لا مكان لملفات أخرى`,
            unreadable: (name) => `${name}: تعذرت قراءة الملف`,
        },
        fa: {
            choose: (many) => (many ? 'انتخاب فایل‌ها' : 'انتخاب فایل'),
            hint: (many) => (many ? 'یا آن‌ها را اینجا رها کنید' : 'یا آن را اینجا رها کنید'),
            size: (limit) => `هر فایل تا ${limit}`,
            count: (limit, format) => `حداکثر ${format.number(limit)} فایل`,
            remove: (name) => `حذف ${name}`,
            retry: (name) => `تلاش دوباره برای ${name}`,
            progress: (name) => `بارگذاری ${name}`,
            type: (name) => `${name}: این نوع فایل پذیرفته نمی‌شود`,
            large: (name) => `${name}: فایل بیش از حد بزرگ است`,
            surplus: (name) => `${name}: جایی برای فایل بیشتر نیست`,
            unreadable: (name) => `${name}: فایل خوانده نشد`,
        },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Item = Schema.Struct({ id: Schema.String, name: Schema.String, type: Schema.optional(Schema.String), size: Schema.optional(Schema.Int), url: Schema.optional(Schema.String), file: Schema.optional(Schema.instanceOf(File)) });

type Item = typeof Item.Type;

const Reason = Schema.Literals(['type', 'large', 'surplus', 'unreadable']);

const Rejection = Schema.Struct({ name: Schema.String, reason: Reason });

const Messages = UiSchema.TaggedEnum({ Dragged: { event: ExternalDrop.Event }, RequestedPicker: {}, Selected: { files: Schema.Array(Schema.instanceOf(File)) }, Removed: { id: Schema.String } });

const Events = UiSchema.TaggedEnum({ Updated: { value: Schema.Array(Item) } });

const Props = Schema.Struct({ value: Schema.Array(Item), accept: Schema.Array(Schema.String), directories: Schema.Boolean, multiple: Schema.Boolean, maximumSize: Schema.optional(Schema.ByteSize), maximumCount: Schema.optional(Schema.Int), locked: Schema.Boolean });

const Model = Schema.Struct({ isDraggedOver: Schema.Boolean, rejections: Schema.Array(Rejection) });

interface Limits {
    readonly accept?: readonly string[] | undefined;
    readonly directories?: boolean | undefined;
    readonly maximumSize?: ByteSize.Input | undefined;
    readonly maximumCount?: number | undefined;
}

interface Options<Msg, R> extends Omit<InputField<readonly Item[], Msg, R>, 'onClear'>, Limits {
    readonly multiple?: boolean | undefined;
    readonly status?: ((item: Item) => { readonly progress?: number | undefined; readonly failed?: string | undefined } | undefined) | undefined;
    readonly onRetry?: ((item: Item) => Msg) | undefined;
    readonly renderItem?: ((item: Item) => View.Input<Msg, R>) | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const BrowseButton = Html.ref('InputFileBrowse', 'button');

const Preview = Mount.makeStream('InputFilePreview', { args: { file: Schema.instanceOf(File) } }, (node: HTMLImageElement, { file }) =>
    Stream.callback<never>(() =>
        Effect.acquireRelease(
            Effect.sync(() => Object.assign(node, { src: URL.createObjectURL(file) })),
            ({ src }) => Effect.sync(() => URL.revokeObjectURL(src)),
        ),
    ),
);

const toItem = (file: File, path: string): Item => ({ id: `${path}:${file.size}:${file.lastModified}`, name: path, type: file.type, size: file.size, file });

const toRejections = (names: readonly string[], reason: typeof Reason.Type): readonly (typeof Rejection.Type)[] => names.map((name) => ({ name, reason }));

const addItems = ($: Component.Update<typeof Model.Type, typeof Messages.Type, typeof Events.Type, typeof Props.Type>, added: readonly Item[], rejections: readonly (typeof Rejection.Type)[]) => {
    const { value, multiple, maximumSize, maximumCount = added.length + value.length } = $.props;
    const currentItems = multiple ? value : [];
    const isTooLarge = ({ size = 0 }: Item) => maximumSize !== undefined && ByteSize.isGreaterThan(ByteSize.fromInputUnsafe(size), maximumSize);
    const newItems = Array.dedupeWith(added, (first, second) => first.id === second.id).filter((item) => !isTooLarge(item) && !currentItems.some(({ id }) => id === item.id));
    const [accepted, surplus] = Array.splitAt(newItems, multiple ? Math.max(0, maximumCount - currentItems.length) : 1);
    const listNames = (items: readonly Item[]) => items.map(({ name }) => name);
    const nextModel = $.set({ isDraggedOver: false, rejections: [...rejections, ...toRejections(listNames(added.filter(isTooLarge)), 'large'), ...toRejections(listNames(surplus), 'surplus')] });
    return accepted.length === 0 ? nextModel : nextModel.emit(Events.Updated({ value: [...currentItems, ...accepted] }));
};

const FilePicker = Html.component({ name: 'InputFile', props: Props, model: Model, message: Messages, events: Events, reads: { locale: { provider: LocaleProvider, optional: true } }, restore: false }).make({
    init: () => ({ isDraggedOver: false, rejections: [] }),
    update: {
        Dragged: ($, { event }) =>
            ExternalDrop.Event.match(event, {
                Targeted: () => $.evolve({ isDraggedOver: true }),
                Exited: () => $.evolve({ isDraggedOver: false }),
                Received: ({ files, rejected, surplus, unreadable }) =>
                    addItems(
                        $,
                        files.map(({ file, path }) => toItem(file, path)),
                        [...toRejections(rejected, 'type'), ...toRejections(surplus, 'surplus'), ...toRejections(unreadable, 'unreadable')],
                    ),
            }),
        RequestedPicker: ($) => ($.props.locked ? $.model : $.run(HtmlFiles.pick(({ files }) => Messages.Selected({ files }), { accept: $.props.accept, multiple: $.props.multiple }))),
        Selected: ($, { files }) => {
            const isAccepted = (file: File) => ExternalDrop.matches($.props.accept, file);
            return addItems(
                $,
                files.filter(isAccepted).map((file) => toItem(file, file.name)),
                toRejections(
                    files.filter((file) => !isAccepted(file)).map(({ name }) => name),
                    'type',
                ),
            );
        },
        Removed: ($, { id }) =>
            $.set({ isDraggedOver: false, rejections: [] })
                .run(Command.asNoop(HtmlCommand.Focus.make({ ref: BrowseButton })))
                .emit(Events.Updated({ value: $.props.value.filter((item) => item.id !== id) })),
    },
    parts: (p, { isDraggedOver, rejections }) => {
        const { accept, directories, multiple, maximumSize, maximumCount, locked } = p.props;
        const { locale } = p.reads;
        const labels = texts(locale);
        const format = Format.of(locale ?? new Intl.Locale('en'));
        return {
            labels,
            format,
            limits: [maximumSize === undefined ? undefined : labels.size(format.bytes(maximumSize)), maximumCount === undefined ? undefined : labels.count(maximumCount)].filter(Predicate.isNotUndefined),
            errors: rejections.map(({ name, reason }) => labels[reason](name)),
            target: p.part('div', (b) =>
                b
                    .attr('data-dragging-over', isDraggedOver ? '' : undefined)
                    .onMount(ExternalDrop({ accept, directories, multiple, disabled: locked }).pipe(Mount.map((event) => Messages.Dragged({ event }))))
                    .on('paste', ({ files }) => (files.length === 0 || locked ? undefined : Messages.Selected({ files })), { preventDefault: true }),
            ),
            browse: p.part('button', (b) =>
                b
                    .ref(BrowseButton)
                    .attr('type', 'button')
                    .on('click', () => Messages.RequestedPicker()),
            ),
            remove: p.part('button', (b, id: string) => b.attr('type', 'button').on('click', () => Messages.Removed({ id }))),
        };
    },
});

// --- [DRAWING] -------------------------------------------------------------------------

const draw = <Msg, R = never>(h: Html.H<Msg>, { value, accept = [], directories = false, multiple = false, maximumSize, maximumCount, status, onRetry, renderItem, onUpdate, onCommit, ...frame }: Options<Msg, R>) =>
    FilePicker(h, {
        key: frame.key,
        props: { value: value ?? [], accept, directories, multiple, maximumSize: maximumSize === undefined ? undefined : ByteSize.fromInputUnsafe(maximumSize), maximumCount, locked: frame.busy === true || (frame.disabled !== undefined && frame.disabled !== false) },
        onEmit: { Updated: (event) => (onCommit ?? onUpdate)?.(event.value) },
        view: ({ labels, format, limits, errors, target, browse, remove }) => {
            const iconButton = { variant: 'ghost', size: 'xs', shape: 'square' } as const;
            const drawItem = (item: Item) => {
                const { progress, failed } = status?.(item) ?? {};
                const isPicture = item.type?.startsWith('image/') === true;
                const thumbnail = item.file === undefined ? h.img.attrs({ alt: '', src: item.url }) : h.img.attr('alt', '').onMount(Preview({ file: item.file }));
                return ListItem(
                    h,
                    {
                        label: item.name,
                        description: failed ?? (item.size === undefined ? undefined : format.bytes(ByteSize.fromInputUnsafe(item.size))),
                        leading: isPicture ? thumbnail : Icon(h, FileText),
                        trailing: [
                            progress === undefined || failed !== undefined ? undefined : h.progress.key('progress').attrs({ value: `${progress}`, 'aria-label': labels.progress(item.name) }),
                            renderItem === undefined ? undefined : h.span.key('content').children(renderItem(item)),
                            failed === undefined || onRetry === undefined
                                ? undefined
                                : decorate(h.button.key('retry'), 'button', iconButton)
                                      .attrs({ type: 'button', 'aria-label': labels.retry(item.name) })
                                      .on('click', () => onRetry(item))
                                      .children(Icon(h, RotateCw)),
                            remove(decorate(h.button.key('remove'), 'button', iconButton), item.id)
                                .attr('aria-label', labels.remove(item.name))
                                .disabled(frame.busy === true)
                                .children(Icon(h, X)),
                        ],
                    },
                    decorate(h.li.key(item.id), 'item', { tone: failed === undefined ? undefined : 'danger' }),
                );
            };
            return InputField(h, { ...frame, description: [frame.description, ...limits].filter(Predicate.isNotUndefined).join('. ') || undefined, errors: [...(frame.errors ?? []), ...errors], labelElement: 'legend', filled: (value ?? []).length > 0 }, (field) =>
                target(field.group(h.div))
                    .attr('class', 'part-files')
                    .children(h.div.class('part-dropZone').children(browse(field.member(decorate(h.button, 'button'))).children(labels.choose(multiple)), h.span.children(labels.hint(multiple))), value === null || value.length === 0 ? undefined : h.ul.attr('aria-label', frame.label).children(value.map(drawItem))),
            );
        },
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const InputFile = Object.assign(draw, { Item });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InputFile };
