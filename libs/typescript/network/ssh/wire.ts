import { SshReader, SshWriter } from '@peculiar/ssh';
import { type Array, Bytes, Chunk, Data, Effect, Match, Predicate, SynchronizedRef } from 'effect';
import { SshError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = number | bigint | boolean | string | Uint8Array | { readonly raw: Uint8Array } | readonly Field[];

class Wire<E> extends Data.Class<{ readonly subject: string; readonly maximum: number; readonly pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E> }> {
    static readonly pack = (fields: readonly Field[]): Uint8Array => {
        const writer = new SshWriter();
        fields.forEach((field) => write(field, writer));
        return writer.toUint8Array();
    };

    readonly #rest = SynchronizedRef.makeUnsafe<Uint8Array>(new Uint8Array());

    readonly #next = SynchronizedRef.modifyEffect(
        this.#rest,
        Effect.fnUntraced({ self: this }, function* (this: Wire<E>, buffer: Uint8Array) {
            const header = yield* gather(this.pull, 4, buffer);
            const length = new SshReader(header).readUint32();
            yield* length > this.maximum ? SshError.of({ _tag: 'Protocol', detail: `message length ${length}` }, this.subject) : Effect.void;
            const packet = yield* gather(this.pull, 4 + length, header);
            return [packet.subarray(4, 4 + length), packet.subarray(4 + length)] as const;
        }),
    );

    readonly read = <A>(decode: (reader: SshReader, malformed: (cause: unknown) => SshError) => A) =>
        Effect.flatMap(this.#next, (frame) => {
            const malformed = (cause: unknown) => SshError.of({ _tag: 'Protocol', detail: `malformed message ${frame.subarray(0, 8).toHex()}` }, this.subject, cause);
            return Effect.try({ try: () => decode(new SshReader(frame), malformed), catch: malformed });
        });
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

const gather = <E>(pull: Effect.Effect<Array.NonEmptyReadonlyArray<Uint8Array>, E>, needed: number, buffer: Uint8Array): Effect.Effect<Uint8Array, E> => {
    const collect = (parts: Chunk.Chunk<Uint8Array>, remaining: number): Effect.Effect<Uint8Array, E> =>
        Effect.flatMap(pull, (incoming) => {
            const next = Chunk.appendAll(parts, Chunk.fromArrayUnsafe(incoming));
            const left = incoming.reduce((count, bytes) => count - bytes.length, remaining);
            return left > 0 ? collect(next, left) : Effect.succeed(next.length === 1 ? incoming[0] : Bytes.concat(Chunk.toReadonlyArray(next)));
        });
    return buffer.length >= needed ? Effect.succeed(buffer) : collect(buffer.length === 0 ? Chunk.empty() : Chunk.of(buffer), needed - buffer.length);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Wire };
