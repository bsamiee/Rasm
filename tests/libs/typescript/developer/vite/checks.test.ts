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

const built = ({
    modules,
    options = { output: { format: 'es' } },
    plugins = [],
    sourcemap = false,
}: {
    readonly modules: Record.ReadonlyRecord<string, string>;
    readonly options?: Rolldown.InputOptions & { readonly output: Rolldown.OutputOptions };
    readonly plugins?: readonly Plugin[];
    readonly sourcemap?: boolean | 'hidden';
}) => {
    const logged = { warn: new Array<string | undefined>(), info: new Array<string | undefined>(), debug: new Array<string | undefined>() };
    const sources: Plugin = {
        name: 'sources',
        enforce: 'pre',
        resolveId: (id) => (Record.has(modules, id) ? id : undefined),
        load: (id) => modules[id],
    };
    const seen: Plugin = {
        name: 'seen',
        onLog(level, log) {
            logged[level].push(log.code);
        },
    };
    const result = build({ configFile: false, root: import.meta.dirname, customLogger: createLogger('silent'), logLevel: 'silent', plugins: [sources, ...plugins, seen], build: { write: false, sourcemap, rolldownOptions: { input: Record.keys(modules).slice(0, 1), ...options } } });
    return { result, logged: logged.warn };
};

const cycle = (entry: string, peer: string, head = '1') => ({
    [entry]: `import { peer } from ${Formatter.formatJson(peer)}; export const head = ${head}; console.log(peer);`,
    [peer]: `import { head } from ${Formatter.formatJson(entry)}; export const peer = head + 1;`,
});

const firstChunk = (output: Awaited<ReturnType<typeof build>>) => ('output' in output ? output.output[0] : undefined);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('rolldown warnings refused by checks', () => {
    it('fails the build on warnings that a plain build survives', async () => {
        const spec = {
            modules: { entry: "import * as ns from 'a';\nconsole.log(ns.c);\n", a: 'export const b = 1;\n' },
        } as const;
        const plain = built(spec);

        await plain.result;

        expect(plain.logged).toContain('IMPORT_IS_UNDEFINED');
        await expect(built({ ...spec, plugins: [checks()] }).result).rejects.toMatchObject({ errors: [{ code: 'IMPORT_IS_UNDEFINED' }] });
    });

    it.for([
        { partition: 'local eval', modules: { [LOCAL_ENTRY]: "console.log(eval('1'));\n" }, code: 'EVAL' },
        { partition: 'local cycle', modules: cycle(LOCAL_ENTRY, LOCAL_PEER), code: 'CIRCULAR_DEPENDENCY' },
        { partition: 'mixed cycle', modules: cycle(VENDOR_ENTRY, LOCAL_PEER), code: 'CIRCULAR_DEPENDENCY' },
    ])('refuses $partition with $code', async ({ modules, code }) => {
        await expect(built({ modules, plugins: [checks()] }).result).rejects.toMatchObject({ errors: [{ code }] });
    });

    it('silences direct eval and cyclic dependencies wholly inside node_modules', async () => {
        const vendor = built({ modules: cycle(VENDOR_ENTRY, VENDOR_PEER, "eval('1')"), plugins: [checks()] });

        await expect(vendor.result).resolves.toMatchObject({ output: [{ type: 'chunk' }] });
        expect(vendor.logged).not.toContain('EVAL');
        expect(vendor.logged).not.toContain('CIRCULAR_DEPENDENCY');
    });

    it.for([
        { location: 'local', peer: LOCAL_PEER, expected: { status: 'rejected', reason: { errors: [{ code: 'MODULE_LEVEL_DIRECTIVE' }] } } },
        { location: 'vendor', peer: VENDOR_PEER, expected: { status: 'fulfilled', value: { output: [{ type: 'chunk' }] } } },
    ])('checks module-level directives by the location of the offending $location module', async ({ expected, peer }) => {
        const spec = {
            modules: {
                [LOCAL_ENTRY]: `import { mark } from ${Formatter.formatJson(peer)}; console.log(mark);`,
                [peer]: "'use client'; export const mark = 'verified';",
            },
        } as const;
        const plain = built(spec);
        await plain.result;

        expect(plain.logged).toContain('MODULE_LEVEL_DIRECTIVE');

        const checked = built({ ...spec, plugins: [checks()] });

        await expect(Promise.allSettled([checked.result])).resolves.toMatchObject([expected]);
        expect(checked.logged).not.toContain('MODULE_LEVEL_DIRECTIVE');
    });

    it('refuses hidden sourcemaps and strips embedded sources when sourcemaps are enabled', async () => {
        const plugin = checks();
        const emitted = await built({ modules: { [LOCAL_ENTRY]: 'console.log(1);\n' }, plugins: [plugin], sourcemap: true }).result;

        await expect(built({ modules: { [LOCAL_ENTRY]: 'export const value = 1;\n' }, plugins: [plugin], sourcemap: 'hidden' }).result).rejects.toThrow(/unsupported sourcemap hidden/u);
        expect(firstChunk(emitted)?.map?.sourcesContent).toBeUndefined();
        expect(firstChunk(emitted)?.map?.sources).toStrictEqual(['tests/libs/typescript/developer/vite/__checks-entry__.js']);
    });

    it('preserves explicit sourcemap source inclusion and caller-supplied paths', async () => {
        const source = 'console.log(73);\n';
        const emitted = await built({ modules: { [LOCAL_ENTRY]: source }, options: { output: { format: 'es', sourcemapExcludeSources: false, sourcemapPathTransform: () => 'fixture/source.js' } }, plugins: [checks()], sourcemap: true }).result;

        expect(firstChunk(emitted)?.map).toMatchObject({ sources: ['fixture/source.js'], sourcesContent: [source] });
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

    it('appends the requested query after a resolver-supplied query rather than replacing it', async () => {
        const queried = '\0fixture?mode=inline&a=1';
        const resolved: Record.ReadonlyRecord<string, string> = { '#subpath': '\0fixture?mode=inline' };
        const resolver: Plugin = { name: 'fixture-resolver', enforce: 'pre', resolveId: (id) => resolved[id] };
        const output = await built({ modules: { entry: "import value from '#subpath?a=1'; console.log(value);", [queried]: "export default 'query-preserved';" }, plugins: [checks(), resolver] }).result;

        expect(firstChunk(output)?.code).toContain('query-preserved');
    });

    it('leaves the resolved external module id unchanged', async () => {
        const resolved: Record.ReadonlyRecord<string, Rolldown.ResolveIdResult> = { '#subpath': { id: 'fixture-external', external: true } };
        const resolver: Plugin = { name: 'fixture-resolver', enforce: 'pre', resolveId: (id) => resolved[id] };
        const output = await built({ modules: { entry: "import value from '#subpath?a=1'; console.log(value);" }, plugins: [checks(), resolver] }).result;

        expect(firstChunk(output)?.imports).toStrictEqual(['fixture-external']);
    });
});
