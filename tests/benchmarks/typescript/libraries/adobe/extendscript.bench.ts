import { Buffer } from 'node:buffer';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { type Options, parse } from 'acorn';
import { Array, Effect, FileSystem, Option, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(1, 100);
const ES3: Options = { ecmaVersion: 3, allowReserved: 'never', preserveParens: true };
const SUMMARY = [
    '    const { label, ...metadata } = page;',
    '    const width: number = metadata.bounds?.[2] ?? 0;',
    '    const height = metadata.bounds?.[3] ?? 0;',
    '    const missing = metadata.links.filter(({ missing }) => missing).map(({ path }) => path);',
    '    return { label, default: metadata.default, area: width * height, links: [...missing] };',
];

// --- [MODELS] --------------------------------------------------------------------------

const toJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const decodeEscaped = Schema.decodeUnknownSync(Schema.String);
const decodeJson = Schema.decodeUnknownSync(Schema.fromJsonString(Schema.Json));

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = (source: string) => ExtendScript.lower(source, 'preflight.ts');
const bundle = (entry: string, name?: string) => bundleScript.call({ id: import.meta.filename }, entry, name);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/extendscript', () => {
    it('preflight script lowering, host injection, and module bundling', ({ bench, random }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const run = Effect.runPromiseWith(yield* Effect.context());
            const folder = yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-bench-extendscript-' });
            const [host, shim, sham] = yield* Effect.promise(() => Promise.all([bundle('@rasm/extendscript/host.es5', 'host'), bundle(fileURLToPath(import.meta.resolve('es5-shim/es5-shim.js'))), bundle(fileURLToPath(import.meta.resolve('es5-shim/es5-sham.js')))]));
            const rows = yield* Effect.forEach(SIZES, (kilobytes) =>
                Effect.gen(function* () {
                    const rng = random.fork(String(kilobytes));
                    const page = (index: number) => ({
                        label: `Proof-${index} — Packaging`,
                        bounds: index % 13 === 0 ? undefined : [0, 0, rng.int(400, 850), rng.int(600, 1150)],
                        default: index % 3 === 0 ? 'spot' : 'process',
                        links: Array.makeBy(4, (link) => ({ path: `/assets/press-${index}-${link}.tif`, missing: (index + link) % 11 === 0 })),
                    });
                    const pages = Array.makeBy(Math.max(1, Math.floor((kilobytes * 1024 - 500) / (Buffer.byteLength(toJson(page(kilobytes * 5))) + 2))), page);
                    const literal = Array.map(pages, (entry) => `    ${toJson(entry)}`).join(',\n');
                    const source = ExtendScript.program(['function () {', '  const pages = [', literal, '  ];', '  return pages.map((page) => {', ...SUMMARY, '  });', '}'].join('\n'));
                    const entry = join(folder, `preflight-${kilobytes}.ts`);
                    yield* fs.writeFileString(entry, ['const pages = [', literal, '];', 'export const summarize = () => pages.map((page) => {', ...SUMMARY, '});'].join('\n'));
                    const expected = Array.map(pages, ({ label, default: mode, bounds, links }) => ({
                        label,
                        default: mode,
                        area: (bounds?.[2] ?? 0) * (bounds?.[3] ?? 0),
                        links: Array.map(
                            Array.filter(links, ({ missing }) => missing),
                            ({ path }) => path,
                        ),
                    }));
                    return [
                        BenchmarkCase.async(bench, `ExtendScript.lower ${kilobytes} KiB script`, {
                            work: () => run(lower(source)),
                            validate: ({ code, origin }) => {
                                assert.isNotEmpty(parse(code, ES3).body);
                                assert.isTrue(Option.isSome(origin(code.slice(0, code.indexOf('Proof-0')).split('\n').length)));
                            },
                            fingerprint: ({ code, map }) => [code, map],
                        }),
                        BenchmarkCase.async(bench, `ExtendScript.lower+wrap ${kilobytes} KiB script`, {
                            work: () => run(lower(source).pipe(Effect.map(({ code }) => ExtendScript.wrap(code, { host, shim, sham })))),
                            validate: (script) => {
                                assert.strictEqual(parse(script, ES3).body.length, 1);
                                assert.deepStrictEqual<unknown>(decodeJson(decodeURIComponent(decodeEscaped(runInNewContext(script)))), { _tag: 'Value', value: { result: expected } });
                            },
                        }),
                        BenchmarkCase.async(bench, `bundleScript ${kilobytes} KiB module`, {
                            work: () => bundle(entry, 'preflight'),
                            validate: (code) => {
                                assert.isNotEmpty(parse(code, ES3).body);
                                assert.deepStrictEqual<unknown>(decodeJson(runInNewContext(`${code}\nJSON.stringify(preflight.summarize());`)), expected);
                            },
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
