import { Buffer } from 'node:buffer';
import { identity, Match, Predicate, Record } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const toBuffers = (value: unknown): unknown =>
    Match.value(value).pipe(
        Match.when(Predicate.isUint8Array, (bytes) => Buffer.from(bytes.buffer, bytes.byteOffset, bytes.byteLength)),
        Match.when(Array.isArray, (items) => items.map(toBuffers)),
        Match.when(
            (record: unknown): record is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(record) && Object.getPrototypeOf(record) === Object.prototype,
            (record) => Record.map(record, toBuffers),
        ),
        Match.orElse(identity),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { toBuffers };
