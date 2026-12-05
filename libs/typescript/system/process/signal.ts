import { type Option, type Record, Schema, Struct } from 'effect';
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

const SignalSchema = Schema.Literals(Struct.keys(SIGNALS));

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSignal = Schema.decodeUnknownOption(SignalSchema);

const parse = (raw: string): Option.Option<Signal> => {
    const upper = raw.trim().toUpperCase();
    return decodeSignal(upper.startsWith('SIG') ? upper : `SIG${upper}`);
};

const Signal = Object.assign(SignalSchema, { parse });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
