import { Array, Option, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const attribute = 'data-clipboard-items';

// --- [TYPES] ---------------------------------------------------------------------------

const Items = Schema.Array(Schema.Record(Schema.String, Schema.String));

const ItemsJson = Schema.fromJsonString(Items);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = Schema.encodeSync(ItemsJson);

const decode = Schema.decodeOption(ItemsJson);

const read = (data: DataTransfer): typeof Items.Type => {
    const types = data.types.filter((type) => type !== 'Files');
    const carrier = new DOMParser().parseFromString(data.getData('text/html'), 'text/html').querySelector(`[${attribute}]`);
    return Option.getOrElse(decode(carrier?.getAttribute(attribute) ?? ''), () => (types.length === 0 ? [] : [Record.fromIterableWith(types, (type) => [type, data.getData(type)])]));
};

const ClipboardItems = {
    Items,
    Accept: Schema.String.pipe(Schema.Array, Schema.optional),
    Paste: { items: Items, files: Schema.Array(Schema.instanceOf(File)) },
    write: (data: DataTransfer, items: typeof Items.Type): void => {
        const carrier = document.createElement('span');
        const grouped = Array.groupBy(
            items.flatMap((item) => Record.toEntries(item)),
            ([type]) => type,
        );
        const contents = Record.map(grouped, (entries) => entries.map(([, value]) => value).join('\n'));
        const html = contents['text/html'];
        carrier.setAttribute(attribute, encode(items));
        carrier.style.whiteSpace = 'pre-wrap';
        carrier.textContent = html === undefined ? (contents['text/plain'] ?? '') : '';
        Record.toEntries({ ...contents, 'text/html': `${carrier.outerHTML}${html ?? ''}` }).forEach(([type, content]) => data.setData(type, content));
    },
    read,
    paste: (data: DataTransfer) => ({ items: read(data), files: Array.fromIterable(data.files) }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ClipboardItems };
