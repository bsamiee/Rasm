import { Option, Schema, String } from 'effect';
import { parse } from 'tldts-icann';

// --- [VALUES] --------------------------------------------------------------------------

const LITERAL_HOST = /^(?:\d{1,3}(?:\.\d{1,3}){3}|\[[\d.:a-f]+\]|(?:[^\s.\/:]+\.)*localhost)(?=[#\/:?]|$)/iv;
const SCHEME = /^(?:(?:about|view-source):|[a-z][\d+\-.a-z]*:\/\/)/iv;

// --- [TYPES] ---------------------------------------------------------------------------

const Cases = Schema.TaggedUnion({ Blank: {}, Address: { url: Schema.String }, Search: { text: Schema.String }, Tab: { tabId: Schema.Int, windowId: Schema.Int } });

// --- [OPERATIONS] ----------------------------------------------------------------------

const readHost = (text: string) => {
    const isLiteral = LITERAL_HOST.test(text);
    return Option.fromNullOr(URL.parse(`${isLiteral ? 'http' : 'https'}://${text}`)).pipe(
        Option.filter(({ hostname, port, username, password }) => username === '' && password === '' && (isLiteral || ((hostname.includes('.') || port !== '') && hostname.split('.').every(String.isNonEmpty) && !/^[\d.]+$/v.test(hostname)))),
        Option.map(({ hostname, href, port }) => ({ address: Cases.cases.Address.make({ url: href }), isLikely: isLiteral || port !== '' || text.includes('/') || parse(hostname, { extractHostname: false }).isIcann === true })),
    );
};

const read = (typed: string): readonly (typeof Cases.Type)[] => {
    const text = typed.trim();
    const search = Cases.cases.Search.make({ text });
    const stated = SCHEME.test(text) ? Option.map(Option.fromNullOr(URL.parse(text)), ({ href }) => Cases.cases.Address.make({ url: href })) : Option.none();
    const hosted = /\s/v.test(text) ? Option.none() : readHost(text);
    return text === '' ? [Cases.cases.Blank.make({})] : Option.match(stated, { onSome: (address) => [address], onNone: () => Option.match(hosted, { onNone: () => [search], onSome: ({ address, isLikely }) => (isLikely ? [address, search] : [search, address]) }) });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Destination = Object.assign(Cases, { Disposition: Schema.Literals(['foreground', 'background', 'window']), read });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Destination };
