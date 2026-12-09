import { mkdtempDisposableSync } from 'node:fs';
import { writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { Formatter, Record } from 'effect';
import { build, createLogger, type Plugin, type Rolldown } from 'vite';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOCAL_ENTRY = join(import.meta.dirname, '__checks-entry__.js');
const LOCAL_PEER = join(import.meta.dirname, '__checks-peer__.js');
const VENDOR_ENTRY = join(import.meta.dirname, 'node_modules', '__vendor__', 'entry.js');
const VENDOR_PEER = join(import.meta.dirname, 'node_modules', '__vendor__', 'peer.js');

// --- [OPERATIONS] ----------------------------------------------------------------------

const built = ({ modules, options, plugins = [], sourcemap = false }: { readonly modules: Record.ReadonlyRecord<string, string>; readonly options: Rolldown.InputOptions & { readonly output: Rolldown.OutputOptions }; readonly plugins?: readonly Plugin[]; readonly sourcemap?: boolean | 'hidden' }) => {
    const logged: (string | undefined)[] = [];
    const sources: Plugin = {
        name: 'sources',
        enforce: 'pre',
        resolveId: (id) => (Record.has(modules, id) ? id : undefined),
        load: (id) => modules[id],
    };
    const seen: Plugin = {
        name: 'seen',
        onLog(level, log) {
            if (level === 'warn') {
                logged.push(log.code);
            }
        },
    };
    const result = build({ configFile: false, root: import.meta.dirname, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [sources, ...plugins, seen], build: { write: false, sourcemap, rolldownOptions: { input: Record.keys(modules).slice(0, 1), ...options } } });
    return { result, logged };
};

const firstChunk = (output: Awaited<ReturnType<typeof build>>) => ('output' in output ? output.output[0] : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('rolldown warnings refused by checks', () => {
    it('fails the build on warnings that a plain build survives', async () => {
        const spec = {
            options: { output: { format: 'es' } },
            modules: { entry: "import * as ns from 'a';\nconsole.log(ns.c);\n", a: 'export const b = 1;\n' },
        } as const;
        const plain = built(spec);

        await expect(plain.result).resolves.toBeDefined();
        expect(plain.logged).toContain('IMPORT_IS_UNDEFINED');
        await expect(built({ ...spec, plugins: [checks()] }).result).rejects.toMatchObject({ errors: [{ code: 'IMPORT_IS_UNDEFINED' }] });
    });

    it('refuses direct eval and circular dependencies in local modules while silencing both inside node_modules', async () => {
        const localEval = built({ modules: { [LOCAL_ENTRY]: "console.log(eval('1'));\n" }, options: { output: { format: 'es' } }, plugins: [checks()] });
        const localCycle = built({
            modules: {
                [LOCAL_ENTRY]: `import { peer } from ${Formatter.formatJson(LOCAL_PEER)};\nexport const head = 1;\nconsole.log(peer);\n`,
                [LOCAL_PEER]: `import { head } from ${Formatter.formatJson(LOCAL_ENTRY)};\nexport const peer = head + 1;\n`,
            },
            options: { output: { format: 'es' } },
            plugins: [checks()],
        });
        const vendor = built({
            modules: {
                [VENDOR_ENTRY]: `import { peer } from ${Formatter.formatJson(VENDOR_PEER)};\nexport const head = eval('1');\nconsole.log(peer);\n`,
                [VENDOR_PEER]: `import { head } from ${Formatter.formatJson(VENDOR_ENTRY)};\nexport const peer = head + 1;\n`,
            },
            options: { output: { format: 'es' } },
            plugins: [checks()],
        });

        await expect(localEval.result).rejects.toMatchObject({ errors: [{ code: 'EVAL' }] });
        await expect(localCycle.result).rejects.toMatchObject({ errors: [{ code: 'CIRCULAR_DEPENDENCY' }] });
        await expect(vendor.result).resolves.toMatchObject({ output: [{ type: 'chunk' }] });
        expect(vendor.logged).not.toContain('EVAL');
        expect(vendor.logged).not.toContain('CIRCULAR_DEPENDENCY');
    });

    it('refuses hidden sourcemaps and strips embedded sources when sourcemaps are enabled', async () => {
        const plugin = checks();
        const emitted = await built({ modules: { [LOCAL_ENTRY]: 'export const value = 1;\n' }, options: { output: { format: 'es' } }, plugins: [plugin], sourcemap: true }).result;

        expect(plugin.sharedDuringBuild).toBe(true);
        await expect(built({ modules: { [LOCAL_ENTRY]: 'export const value = 1;\n' }, options: { output: { format: 'es' } }, plugins: [plugin], sourcemap: 'hidden' }).result).rejects.toThrow(/unsupported sourcemap hidden/u);
        expect(firstChunk(emitted)?.map?.sourcesContent).toBeUndefined();
    });

    it('resolves package subpath imports with query strings ahead of wildcard #/* patterns', async () => {
        using folder = mkdtempDisposableSync(join(tmpdir(), 'rasm-vite-checks-'));
        await Promise.all([
            writeFile(join(folder.path, 'package.json'), Formatter.formatJson({ type: 'module', imports: { '#/*': './*.ts', '#/*.css': './*.css' } })),
            writeFile(join(folder.path, 'style.css'), '.mark { color: red; }\n'),
            writeFile(join(folder.path, 'entry.ts'), "import css from '#/style.css?inline';\nconsole.log(css);\n"),
        ]);
        const output = await build({ configFile: false, root: folder.path, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [checks()], build: { write: false, rolldownOptions: { input: join(folder.path, 'entry.ts') } } });

        expect(firstChunk(output)?.code).toContain('.mark');
    });
});
