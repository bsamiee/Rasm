import { join } from 'node:path';
import { layer } from '@effect/platform-node/NodeServices';
import { describe, expect, it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { Effect, Function } from 'effect';
import { inject } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const CASE = /^\((?<verdict>fail|pass)\) (?<name>.*?)(?: \[[\d.]+ms\])?\n(?<report>(?: .*\n|\n(?= {2}))*)/gmv;
const COUNT = /^Ran (?<count>\d+) tests? across/mv;

// --- [FIXTURES] ------------------------------------------------------------------------

const { stdout, stderr } = await runProcess(['claude', 'plugin', 'test', join(inject('plugins'), 'sample-plugin')], { accepts: Function.constTrue }).pipe(Effect.provide(layer), Effect.runPromise);
const report = `${stderr}${stdout}`;
const cases = [...report.matchAll(CASE)].map(({ groups }) => ({ name: groups?.['name'], outcome: `${groups?.['verdict']}${groups?.['verdict'] === 'pass' ? '' : `\n${groups?.['report']}`}` }));

// --- [TESTS] ---------------------------------------------------------------------------

describe('a mod under the test runner of its host', () => {
    it.each(cases)('$name', ({ outcome }) => {
        expect(outcome).toBe('pass');
    });

    it('reports every case its host ran', () => {
        expect(cases).toHaveLength(Number(COUNT.exec(report)?.groups?.['count']));
    });
});
