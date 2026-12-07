import { type Option, pipe, type Record, Schema, String, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

type Signal = ChildProcess.Signal;

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIGNALS = {
    SIGABRT: true,
    SIGALRM: true,
    SIGBREAK: true,
    SIGBUS: true,
    SIGCHLD: true,
    SIGCONT: true,
    SIGEMT: true,
    SIGFPE: true,
    SIGHUP: true,
    SIGILL: true,
    SIGINFO: true,
    SIGINT: true,
    SIGIO: true,
    SIGIOT: true,
    SIGKILL: true,
    SIGLOST: true,
    SIGPIPE: true,
    SIGPOLL: true,
    SIGPROF: true,
    SIGPWR: true,
    SIGQUIT: true,
    SIGSEGV: true,
    SIGSTKFLT: true,
    SIGSTOP: true,
    SIGSYS: true,
    SIGTERM: true,
    SIGTRAP: true,
    SIGTSTP: true,
    SIGTTIN: true,
    SIGTTOU: true,
    SIGUNUSED: true,
    SIGURG: true,
    SIGUSR1: true,
    SIGUSR2: true,
    SIGVTALRM: true,
    SIGWINCH: true,
    SIGXCPU: true,
    SIGXFSZ: true,
} as const satisfies Record.ReadonlyRecord<ChildProcess.Signal, true>;

// --- [MODELS] --------------------------------------------------------------------------

const Signal = Object.assign(Schema.Literals(Struct.keys(SIGNALS)), {
    parse: (raw: string): Option.Option<Signal> => pipe(raw, String.trim, String.toUpperCase, (upper) => (upper.startsWith('SIG') ? upper : `SIG${upper}`), decodeSignal),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSignal = Schema.decodeUnknownOption(Signal);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
