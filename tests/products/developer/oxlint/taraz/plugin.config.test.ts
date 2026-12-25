import { execFileSync } from 'node:child_process';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { Record, Schema } from 'effect';
import plugin from 'oxlint-plugin-taraz';
import { expect, it } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const OXLINT = fileURLToPath(new URL('bin/oxlint', import.meta.resolve('oxlint/package.json')));

// --- [TESTS] ---------------------------------------------------------------------------

it('loads the exported configuration and enables every plugin rule as an error', () => {
    const config = fileURLToPath(import.meta.resolve('oxlint-plugin-taraz/plugin.config'));
    const printed = execFileSync(process.execPath, [OXLINT, '--config', config, '--print-config'], { encoding: 'utf-8' });

    expect(Schema.decodeSync(Schema.fromJsonString(Schema.Unknown))(printed)).toMatchObject({ jsPlugins: [fileURLToPath(import.meta.resolve('oxlint-plugin-taraz'))], rules: Record.mapEntries(plugin.rules, (_, name) => [`taraz/${name}`, 'deny']) });
});
