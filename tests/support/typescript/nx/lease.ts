import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, realpathSync } from 'node:fs';
import { rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import process from 'node:process';
import { parseArgs } from 'node:util';
import { UndefinedOr } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const {
    values: { remove },
    positionals: [program, ...args],
} = parseArgs({ allowPositionals: true, options: { remove: { type: 'string', multiple: true, default: [] } } });

const folder = realpathSync(mkdtempSync(join(tmpdir(), 'nx-')));
const child = UndefinedOr.map(program, (name) => spawn(name, args, { cwd: folder, stdio: 'ignore', env: { ...process.env, TMPDIR: folder } }));
process.send?.(folder);
await once(process, 'disconnect');
child?.kill();
const { status } = spawnSync('pkill', ['-KILL', '-f', '--', join(folder, '/')]);
await Promise.all([folder, ...remove].map((path) => rm(path, { recursive: true, force: true, maxRetries: 20 })));
process.exitCode = Number(status === 0);
