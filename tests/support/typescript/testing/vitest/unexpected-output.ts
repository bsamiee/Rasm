import type { Buffer } from 'node:buffer';
import { type ChannelListener, subscribe, unsubscribe } from 'node:diagnostics_channel';
import type { Readable } from 'node:stream';
import { format } from 'node:util';
import { Array } from 'effect';
import type { Plugin } from 'vitest/config';
import type { TestCase, TestModule, TestSuite, Vitest } from 'vitest/node';

// --- [VALUES] --------------------------------------------------------------------------

const printed = new Map<string, Error>();

const clockWarning = /^.*A test is using time, but is not advancing the test clock.*(?:\n|$)/gmv;

// --- [OPERATIONS] ----------------------------------------------------------------------

const unexpected = (writer: string, output: string) => Object.assign(new Error(`${writer} prints\n${output.trimEnd()}`), { stack: '' });

const refuse = (writer: string, state: string, entity: TestCase | TestModule | TestSuite) => {
    const output = entity
        .logs()
        .map(({ content }) => content)
        .join('')
        .replaceAll(clockWarning, '');
    return state === 'passed' && output !== '' ? Promise.reject(unexpected(writer, output)) : undefined;
};

const listen = (listener: ChannelListener, change: typeof subscribe | typeof unsubscribe) => {
    change('console.error', listener);
    change('console.warn', listener);
};

const hear = (message: unknown) => {
    printed.getOrInsertComputed(format(...Array.ensure(message)), (text) => unexpected('Vite or the configuration', text));
};

const watch = ({ config, logger, state }: Vitest): void => {
    const report = () => {
        printed.forEach((error) => {
            state.catchError(error, 'Unexpected Output');
        });
    };
    config.reporters.unshift({
        onTestModuleStart: report,
        onTestCaseResult: (test) => refuse(`${test.project.name} ${test.module.relativeModuleId} > ${test.fullName}`, test.result().state, test),
        onTestSuiteResult: (suite) => refuse(`${suite.project.name} ${suite.module.relativeModuleId} > ${suite.fullName}`, suite.state(), suite),
        onTestModuleEnd: (module) => refuse(`${module.project.name} ${module.relativeModuleId}`, module.state(), module),
        onTestRunEnd: () => {
            [hear, report].forEach((listener) => {
                listen(listener, unsubscribe);
            });
            printed.clear();
        },
    });
    listen(report, subscribe);
    [logger.outputStream, logger.errorStream].forEach((stream) => {
        stream.on('pipe', (source: Readable) => {
            source.on('data', (chunk: Buffer) => {
                state.catchError(unexpected('A process of the run', chunk.toString()), 'Unexpected Output');
            });
        });
    });
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const unexpectedOutput: Plugin = {
    name: 'unexpected-output',
    config: () => {
        listen(hear, unsubscribe);
        listen(hear, subscribe);
    },
    configureVitest: ({ vitest, project }) => (vitest.projects[0] === project ? watch(vitest) : undefined),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { unexpectedOutput };
