import { Result, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const record = /^(?<pid>\d+) \((?<name>.*)\) (?<state>\S) (?<parentPid>\d+) (?<group>\d+) (?<session>\d+)(?: -?\d+){7} (?<user>\d+) (?<system>\d+)(?: -?\d+){6} (?<start>\d+) /sv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownResult(Schema.Struct({ ...Struct.Record(['pid', 'parentPid', 'group'], Schema.FiniteFromString.check(Schema.isUint32())), ...Struct.Record(['name', 'state', 'session'], Schema.String), ...Struct.Record(['user', 'system', 'start'], Schema.BigIntFromString) }));
const processStat = (text: string) => Result.map(decode(record.exec(text)?.groups), ({ user, system, ...fields }) => ({ ...fields, cpu: user + system }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { processStat };
