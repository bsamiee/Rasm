import { type Option, pipe, type Record, Schema, String, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';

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
    parse: (raw: string): Option.Option<ChildProcess.Signal> => pipe(raw, String.trim, String.toUpperCase, String.replace(/^(?!SIG)/u, 'SIG'), Schema.decodeUnknownOption(Signal)),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
