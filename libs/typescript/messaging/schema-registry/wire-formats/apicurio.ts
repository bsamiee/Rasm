import { Buffer } from 'node:buffer';
import { Array, Match, Option, Predicate, Schema, String } from 'effect';
import { WireFormat } from '#/wire-format';

// --- [VALUES] --------------------------------------------------------------------------

const integers = { 4: { read: (bytes: Buffer) => bytes.readInt32BE(), write: (bytes: Buffer, id: number) => bytes.writeInt32BE(id) }, 8: { read: (bytes: Buffer) => Number(bytes.readBigInt64BE()), write: (bytes: Buffer, id: number) => bytes.writeBigInt64BE(BigInt(id)) } };

const idOptions = ['contentId', 'globalId'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Width = keyof typeof integers;

class ApicurioWireFormat extends WireFormat {
    constructor({ placement = 'payload', idOption = 'contentId', width = 4 }: { readonly placement?: 'payload' | 'header' | undefined; readonly idOption?: (typeof idOptions)[number] | undefined; readonly width?: Width | undefined } = {}) {
        const headerOf = (serdeType: string, name: string) => `apicurio.${String.toLowerCase(serdeType)}.${name}`;
        const identities = [{ name: idOption, key: 'id' }, ...idOptions.filter((other) => other !== idOption).map((name) => ({ name, key: name }))];
        super({
            write: (payload, { id }, { serdeType }) => ({ header: () => ({ payload, headers: { [headerOf(serdeType, idOption)]: encodeId(8, id) } }), payload: () => ({ payload: Buffer.concat([Buffer.alloc(1), encodeId(width, id), payload]) }) })[placement](),
            read: (message, { serdeType, headers }) =>
                Array.findFirst(identities, ({ name, key }) => Option.map(Array.last(Array.ensure(headers[headerOf(serdeType, name)] ?? [])), (header) => ({ identity: { [key]: decodeHeader(header) }, offset: 0 }))).pipe(
                    Option.getOrElse(() => ({ identity: { id: message[0] === 0 ? integers[width].read(message.subarray(1)) : undefined }, offset: 1 + width })),
                ),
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
    Match.orElse((header) => Number(decodeText(header))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApicurioWireFormat };
