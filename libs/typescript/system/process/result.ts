import { Data, String } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { ProcessError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const decoder = new TextDecoder();

// --- [TYPES] ---------------------------------------------------------------------------

class ProcessResult extends Data.Class<Pick<ProcessError, 'subject' | 'cwd'> & { readonly status: ChildProcessSpawner.ExitStatus; readonly stdoutBytes: Uint8Array; readonly stderrBytes: Uint8Array }> {
    // --- [OUTPUT]

    get stdout() {
        return decoder.decode(this.stdoutBytes);
    }

    get stderr() {
        return decoder.decode(this.stderrBytes);
    }

    get text() {
        return this.stdout.replace(/(?<![\n\r])[\n\r]+$/v, '');
    }

    get lines(): readonly string[] {
        return [...String.linesIterator(this.text)];
    }

    // --- [TERMINATION]

    hasExitCode(...codes: readonly number[]) {
        return this.status._tag === 'Exited' && codes.includes(this.status.code);
    }

    toError() {
        const { subject, cwd, status, stdout, stderr } = this;
        return ProcessError.of(status, subject, undefined, { ...(cwd !== undefined && { cwd }), stdout, stderr });
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessResult };
