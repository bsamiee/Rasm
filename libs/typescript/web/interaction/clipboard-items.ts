import { Array, Option, Record, Schema } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const attribute = 'data-clipboard-items';

// --- [TYPES] ---------------------------------------------------------------------------

const Item = Schema.Record(Schema.String, Schema.String);

const ItemsJson = Item.pipe(Schema.Array, Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = Schema.encodeSync(ItemsJson);

const decode = Schema.decodeOption(ItemsJson);

const ClipboardItems = {
    Item,
    write: (data: DataTransfer, items: readonly (typeof Item.Type)[]): void => {
        const carrier = document.createElement('span');
        const contents = Record.fromIterableWith(Array.dedupe(items.flatMap(Record.keys)), (type) => [type, items.flatMap((item) => Array.fromNullishOr(item[type])).join('\n')]);
        const { 'text/plain': text = '', 'text/html': html } = contents;
        carrier.setAttribute(attribute, encode(items));
        carrier.style.whiteSpace = 'pre-wrap';
        carrier.textContent = html === undefined ? text : '';
        Record.toEntries({ ...contents, 'text/html': `${carrier.outerHTML}${html ?? ''}` }).forEach(([type, content]) => data.setData(type, content));
    },
    read: (data: DataTransfer): readonly (typeof Item.Type)[] => {
        const types = data.types.filter((type) => type !== 'Files');
        const carrier = new DOMParser().parseFromString(data.getData('text/html'), 'text/html').querySelector(`[${attribute}]`);
        return decode(carrier?.getAttribute(attribute) ?? '').pipe(Option.getOrElse(() => (types.length === 0 ? [] : [Record.fromIterableWith(types, (type) => [type, data.getData(type)])])));
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ClipboardItems };
