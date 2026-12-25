import { Data, String } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { ProcessError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

class ProcessResult extends Data.Class<{ readonly subject: string; readonly cwd?: string; readonly status: ChildProcessSpawner.ExitStatus; readonly stdoutBytes: Uint8Array; readonly stderr: string }> {
    get stdout() {
        return new TextDecoder().decode(this.stdoutBytes);
    }

    get text() {
        return this.stdout.replace(/(?<![\n\r])[\n\r]+$/v, '');
    }

    get lines(): readonly string[] {
        return [...String.linesIterator(this.text)];
    }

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
