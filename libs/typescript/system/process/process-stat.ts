import { DateTime, Result, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const root = '/proc';
const RECORD = /^(?<pid>\d+) \((?<name>.*)\) (?<state>\S) (?<parentPid>\d+) (?<group>\d+) (?<session>\d+)(?: -?\d+){7} (?<user>\d+) (?<system>\d+)(?: -?\d+){6} (?<start>\d+) /sv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const ProcessStat = {
    root,
    bootId: `${root}/sys/kernel/random/boot_id`,
    file: (pid: number | string, field: string) => `${root}/${pid}/${field}`,
    isPid: (name: string) => /^\d+$/v.test(name),
    instanceOf: (started: DateTime.Utc) => `${DateTime.toEpochSeconds(started)}`,
    isDead: (state: string) => /^[XZx]/v.test(state),
    parse: (text: string, bootId: string) => Result.map(decode(RECORD.exec(text)?.groups), ({ user, system, ...fields }) => ({ ...fields, cpu: user + system, instance: `${bootId.trim()}:${fields.start}` })),
};

const decode = Schema.decodeUnknownResult(Schema.Struct({ ...Struct.Record(['pid', 'parentPid', 'group'], Schema.FiniteFromString.check(Schema.isUint32())), ...Struct.Record(['name', 'state', 'session'], Schema.String), ...Struct.Record(['user', 'system', 'start'], Schema.BigIntFromString) }));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessStat };
