import { delimiter, join } from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { chromium } from '@playwright/test';
import { runProcess } from '@rasm/process/run';
import devtools from 'chrome-devtools-mcp/package.json' with { type: 'json' };
import { Cause, Effect, FileSystem, Option, Record, Schema, Sink, Stream } from 'effect';
import { ChildProcess } from 'effect/process';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAddress = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['DevTools listening on ', Schema.URLFromString]));
const listening = Sink.reduceWhile(Option.none<string>, Option.isNone, (_, line: string) => Option.map(decodeAddress(line), ([, url]) => url.href));

const prepareChrome = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const home = yield* fs.makeTempDirectoryScoped();
    const config = join(home, '.config');
    const profile = join(config, 'google-chrome');
    const commands = join(home, 'bin');
    yield* fs.makeDirectory(commands);
    yield* fs.symlink(fileURLToPath(new URL(devtools.bin['chrome-devtools'], import.meta.resolve('chrome-devtools-mcp/package.json'))), join(commands, 'chrome-devtools'));
    const PATH = [commands, process.env['PATH']].join(delimiter);
    Record.toEntries({ PATH, HOME: home, CHROME_CONFIG_HOME: config, XDG_CONFIG_HOME: config, XDG_RUNTIME_DIR: home, CHROME_DEVTOOLS_MCP_NO_UPDATE_CHECKS: 'true', CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS: 'true' }).forEach(([name, value]) => {
        vi.stubEnv(name, value);
    });
    yield* fs.makeDirectory(join(profile, 'Default'), { recursive: true });
    yield* fs.writeFileString(join(profile, 'Default', 'Preferences'), '{ "extensions": { "ui": { "developer_mode": true } } }');
    yield* Effect.addFinalizer(() => Effect.orDie(runProcess(['chrome-devtools', 'stop'])));
    return Effect.fnUntraced(function* (...flags: readonly string[]) {
        const chrome = yield* ChildProcess.make(chromium.executablePath(), ['--headless=new', '--no-sandbox', '--no-first-run', '--enable-unsafe-extension-debugging', '--remote-debugging-port=0', `--user-data-dir=${profile}`, ...flags, 'about:blank'], { stdin: 'ignore', stdout: 'ignore', forceKillAfter: '5 seconds' });
        const [address, logs] = yield* chrome.stderr.pipe(Stream.decodeText, Stream.splitLines, Stream.peel(listening));
        yield* logs.pipe(Stream.runDrain, Effect.tapError(Effect.logError), Effect.forkScoped);
        return yield* Effect.fromOption(address, () => new Cause.NoSuchElementError('Chrome closed stderr before reporting its DevTools address'));
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { prepareChrome };
