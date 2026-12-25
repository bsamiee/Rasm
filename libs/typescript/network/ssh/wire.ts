import { SshReader, SshWriter } from '@peculiar/ssh';
import { type Array, Bytes, Data, Effect, Match, Predicate } from 'effect';
import { SshError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | bigint | boolean | string | Uint8Array | { readonly raw: Uint8Array } | readonly Field[];

class Wire<E> extends Data.Class<{ readonly subject: string; readonly maximum: number; readonly pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E> }> {
    static readonly pack = (fields: readonly Field[]): Uint8Array => {
        const writer = new SshWriter();
        fields.forEach((field) => write(field, writer));
        return writer.toUint8Array();
    };

    readonly next = Effect.fnUntraced({ self: this }, function* (this: Wire<E>, buffer: Uint8Array) {
        const header = yield* gather(this.pull, 4, buffer);
        const length = new SshReader(header).readUint32();
        yield* length > this.maximum ? SshError.of({ _tag: 'Protocol', detail: `message length ${length}` }, this.subject) : Effect.void;
        const packet = yield* gather(this.pull, 4 + length, header);
        return [packet.subarray(4, 4 + length), packet.subarray(4 + length)] as const;
    });

    readonly read = <A>(frame: Uint8Array, decode: (reader: SshReader) => A) => Effect.try({ try: () => decode(new SshReader(frame)), catch: SshError.from({ _tag: 'Protocol', detail: `malformed message ${frame.subarray(0, 8).toHex()}` }, this.subject) });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const write: (field: Field, writer: SshWriter) => void = Match.fn((field: Field, _writer: SshWriter) => field).pipe(
    Match.when(Predicate.isNumber, (value, _field, writer) => writer.writeUint32(value)),
    Match.when(Predicate.isBigInt, (value, _field, writer) => writer.writeUint64(value)),
    Match.when(Predicate.isBoolean, (value, _field, writer) => writer.writeUint8(value ? 1 : 0)),
    Match.when(Predicate.isString, (value, _field, writer) => writer.writeString(value)),
    Match.when(Predicate.isUint8Array, (value, _field, writer) => writer.writeMpInt(value)),
    Match.when(Predicate.hasProperty('raw'), ({ raw }, _field, writer) => writer.writeBytes(raw)),
    Match.orElse((group, _field, writer) => writer.writeMpInt(Wire.pack(group))),
);

const gather = <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, neededLength: number, initial: Uint8Array): Effect.Effect<Uint8Array, E> => {
    const collect = (chunks: readonly Uint8Array[], total: number): Effect.Effect<Uint8Array, E> =>
        total >= neededLength
            ? Effect.succeed(chunks.length > 1 ? Bytes.concat(chunks) : (chunks[0] ?? initial))
            : Effect.flatMap(pull, (incoming) =>
                  collect(
                      [...chunks, ...incoming],
                      incoming.reduce((sum, { length }) => sum + length, total),
                  ),
              );
    return collect(initial.length === 0 ? [] : [initial], initial.length);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Wire };
