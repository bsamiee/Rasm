import { Schema, SchemaTransformation } from 'effect';
import type { ChildProcess } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const PREFIX = 'SIG';

// --- [TYPES] ---------------------------------------------------------------------------

const Signal: Schema.Codec<ChildProcess.Signal, string> = Schema.Trim.pipe(
    Schema.decode(SchemaTransformation.toUpperCase()),
    Schema.decode(SchemaTransformation.transform({ decode: (name): string => (name.startsWith(PREFIX) ? name : `${PREFIX}${name}`), encode: (signal) => signal.slice(PREFIX.length) })),
    Schema.decodeTo(
        Schema.TemplateLiteral([
            PREFIX,
            Schema.Literals([
                'ABRT',
                'ALRM',
                'BREAK',
                'BUS',
                'CHLD',
                'CONT',
                'EMT',
                'FPE',
                'HUP',
                'ILL',
                'INFO',
                'INT',
                'IO',
                'IOT',
                'KILL',
                'LOST',
                'PIPE',
                'POLL',
                'PROF',
                'PWR',
                'QUIT',
                'SEGV',
                'STKFLT',
                'STOP',
                'SYS',
                'TERM',
                'TRAP',
                'TSTP',
                'TTIN',
                'TTOU',
                'UNUSED',
                'URG',
                'USR1',
                'USR2',
                'VTALRM',
                'WINCH',
                'XCPU',
                'XFSZ',
            ]),
        ]),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
