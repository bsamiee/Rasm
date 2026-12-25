import { Schema, SchemaTransformation } from 'effect';
import type { ChildProcess } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

const Signal: Schema.Codec<ChildProcess.Signal, string> = Schema.Trim.pipe(
    Schema.decode(SchemaTransformation.transform({ decode: (name): string => `SIG${name.toUpperCase().replace(/^SIG/v, '')}`, encode: (signal) => signal.slice('SIG'.length) })),
    Schema.decodeTo(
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
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Signal };
