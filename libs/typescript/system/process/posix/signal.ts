import { type Option, pipe, Schema, String } from 'effect';
import type { ChildProcess } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const PREFIX = 'SIG';

// --- [TYPES] ---------------------------------------------------------------------------

const Signal = Object.assign(
    Schema.Literals([
        'SIGABRT',
        'SIGALRM',
        'SIGBREAK',
        'SIGBUS',
        'SIGCHLD',
        'SIGCONT',
        'SIGEMT',
        'SIGFPE',
        'SIGHUP',
        'SIGILL',
        'SIGINFO',
        'SIGINT',
        'SIGIO',
        'SIGIOT',
        'SIGKILL',
        'SIGLOST',
        'SIGPIPE',
        'SIGPOLL',
        'SIGPROF',
        'SIGPWR',
        'SIGQUIT',
        'SIGSEGV',
        'SIGSTKFLT',
        'SIGSTOP',
        'SIGSYS',
        'SIGTERM',
        'SIGTRAP',
        'SIGTSTP',
        'SIGTTIN',
        'SIGTTOU',
        'SIGUNUSED',
        'SIGURG',
        'SIGUSR1',
        'SIGUSR2',
        'SIGVTALRM',
        'SIGWINCH',
        'SIGXCPU',
        'SIGXFSZ',
    ]),
    { parse: (raw: string): Option.Option<ChildProcess.Signal> => pipe(raw, String.trim, String.toUpperCase, (name) => (name.startsWith(PREFIX) ? name : `${PREFIX}${name}`), decodeSignal), shortName: (signal: ChildProcess.Signal): string => signal.slice(PREFIX.length) },
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSignal = Schema.decodeUnknownOption(Signal);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
