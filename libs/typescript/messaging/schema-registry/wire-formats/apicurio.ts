import { Buffer } from 'node:buffer';
import { Array, Match, Option, Predicate, Schema, String } from 'effect';
import { WireFormat } from '#/wire-format';

// --- [VALUES] --------------------------------------------------------------------------

const integers = { 4: { read: (bytes: Buffer) => bytes.readInt32BE(), write: (bytes: Buffer, id: number) => bytes.writeInt32BE(id) }, 8: { read: (bytes: Buffer) => Number(bytes.readBigInt64BE()), write: (bytes: Buffer, id: number) => bytes.writeBigInt64BE(BigInt(id)) } };

// --- [TYPES] ---------------------------------------------------------------------------

type Width = keyof typeof integers;

class ApicurioWireFormat extends WireFormat {
    constructor({ placement = 'payload', kind = 'contentId', width = 4 }: { readonly placement?: 'payload' | 'header' | undefined; readonly kind?: 'contentId' | 'globalId' | undefined; readonly width?: Width | undefined } = {}) {
        const nameOf = (serdeType: string) => `apicurio.${String.toLowerCase(serdeType)}.${kind}`;
        super({
            write: (payload, { id }, { serdeType }) => (placement === 'header' ? { payload, headers: { [nameOf(serdeType)]: encodeId(8, id) } } : { payload: Buffer.concat([Buffer.alloc(1), encodeId(width, id), payload]) }),
            read: (framed, { serdeType, headers }) =>
                Option.match(Array.last(Array.ensure(headers[nameOf(serdeType)] ?? [])), { onSome: (held) => ({ identity: { id: decodeHeader(held) }, offset: 0 }), onNone: () => ({ identity: { id: framed[0] === 0 ? integers[width].read(framed.subarray(1)) : undefined }, offset: 1 + width }) }),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const requireId = Schema.decodeUnknownSync(Schema.Natural);
const decodeText = Schema.decodeUnknownSync(Schema.BigIntFromString);

const encodeId = (width: Width, id: number | undefined) => {
    const bytes = Buffer.alloc(width);
    integers[width].write(bytes, requireId(id));
    return bytes;
};

const decodeHeader = Match.type<unknown>().pipe(
    Match.when(Predicate.isUint8Array, ({ buffer, byteOffset, byteLength }) => {
        const bytes = Buffer.from(buffer, byteOffset, byteLength);
        return byteLength === 4 || byteLength === 8 ? integers[byteLength].read(bytes) : Number(decodeText(bytes.toString()));
    }),
    Match.orElse((held) => Number(decodeText(held))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApicurioWireFormat };
