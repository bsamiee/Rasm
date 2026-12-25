import { spawnSync } from 'node:child_process';
import { execPath } from 'node:process';
import { Runtime } from '@rasm/nx/runtime';
import { Array, Formatter, Schema } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const TASKS = 12;
const program = `import { Effect } from ${Formatter.formatJson(import.meta.resolve('effect'))};
import { Runtime } from ${Formatter.formatJson(import.meta.resolve('@rasm/nx/runtime'))};
const listening = () => ['SIGINT', 'SIGTERM', 'SIGHUP'].map((name) => process.listenerCount(name));
const idle = listening();
const started = Array.from({ length: ${TASKS} }, () => Promise.withResolvers());
const tasks = started.map(({ resolve }) => Runtime(Effect.andThen(Effect.sync(() => resolve(true)), Effect.sleep('1 hour'))));
await Promise.all(started.map(({ promise }) => promise));
const running = listening();
process.kill(process.pid, 'SIGTERM');
const ended = await Promise.allSettled(tasks);
console.log(JSON.stringify({ idle, running, after: listening(), reasons: ended.map(({ reason }) => reason?.message) }));
`;
const decodeAnswer = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ idle: Schema.Array(Schema.Int), running: Schema.Array(Schema.Int), after: Schema.Array(Schema.Int), reasons: Schema.Array(Schema.String) })));

// --- [TESTS] ---------------------------------------------------------------------------

describe(Runtime, () => {
    it('ends every task of a process at one signal, which they await through one listener that goes with the last', () => {
        const { stdout, stderr } = spawnSync(execPath, ['--input-type=module', '--eval', program], { cwd: import.meta.dirname, encoding: 'utf-8' });

        expect(stderr).toBe('');

        const { idle, running, after, reasons } = decodeAnswer(stdout);

        expect({ added: Array.zipWith(running, idle, (now, before) => now - before), after, reasons }).toStrictEqual({ added: [1, 1, 1], after: idle, reasons: Array.replicate('task cancelled by SIGTERM', TASKS) });
    });
});
