import { Buffer } from 'node:buffer';
import { Array, Option, Predicate, Schema, String } from 'effect';
import { WireFormat } from '#/wire-format';

// --- [TYPES] ---------------------------------------------------------------------------

type Width = 4 | 8;

class ApicurioWireFormat extends WireFormat {
    constructor({ placement = 'payload', kind = 'contentId', width = 4 }: { readonly placement?: 'payload' | 'header' | undefined; readonly kind?: 'contentId' | 'globalId' | undefined; readonly width?: Width | undefined } = {}) {
        const nameOf = (serdeType: string) => `apicurio.${String.toLowerCase(serdeType)}.${kind}`;
        super({
            write: (payload, { id }, { serdeType }) => (placement === 'header' ? { payload, headers: { [nameOf(serdeType)]: encodeId(8, id) } } : { payload: Buffer.concat([Buffer.alloc(1), encodeId(width, id), payload]) }),
            read: (framed, { serdeType, headers }) =>
                Option.match(Array.last(Array.ensure(headers[nameOf(serdeType)] ?? [])), { onSome: (held) => ({ identity: { id: decodeHeader(held) }, offset: 0 }), onNone: () => ({ identity: { id: framed.byteLength > width ? decodeId(width, framed.subarray(0, 1 + width)) : undefined }, offset: 1 + width }) }),
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeText = Schema.decodeUnknownSync(Schema.BigIntFromString);
const signed = (width: Width) => Schema.decodeUnknownSync(Schema.Natural.check(Schema.isLessThan(2 ** (8 * width - 1))));

const encodeId = (width: Width, id?: number) =>
    Buffer.from(
        signed(width)(id)
            .toString(16)
            .padStart(2 * width, '0'),
        'hex',
    );
const decodeId = (width: Width, bytes: Uint8Array) => signed(width)(Number(`0x${bytes.toHex()}`));

const decodeHeader = (held: unknown) => {
    const width = Predicate.isUint8Array(held) ? held.byteLength : undefined;
    return Predicate.isUint8Array(held) && (width === 4 || width === 8) ? decodeId(width, held) : Number(decodeText(Predicate.isUint8Array(held) ? new TextDecoder().decode(held) : held));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApicurioWireFormat };
