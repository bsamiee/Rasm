import { Buffer } from 'node:buffer';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { type Options, parse } from 'acorn';
import { Array, Effect, Option, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ES3: Options = { ecmaVersion: 3, allowReserved: 'never', preserveParens: true };

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = (source: string) => ExtendScript.lower(source, 'preflight.ts');
const toJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));
const decodeEscaped = Schema.decodeUnknownSync(Schema.String);
const decodeReply = Schema.decodeSync(Schema.fromJsonString(Schema.Json));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/extendscript compiler pipeline', () => {
    it('lowers press preflight scripts of increasing size to strict ES3 and injects the actual host and compatibility bundles', async ({ bench, random }) => {
        const [host, shim, sham] = await Promise.all([
            bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'),
            bundleScript.call({ id: import.meta.filename }, fileURLToPath(import.meta.resolve('es5-shim/es5-shim.js'))),
            bundleScript.call({ id: import.meta.filename }, fileURLToPath(import.meta.resolve('es5-shim/es5-sham.js'))),
        ]);
        const fragments = { host, shim, sham };
        const rows = Array.map(Array.make(5, 100, 500), (kilobytes) => {
            const rng = random.fork(String(kilobytes));
            const page = (index: number) => ({
                label: `Proof-${index} — Packaging`,
                bounds: index % 13 === 0 ? undefined : [0, 0, rng.int(400, 850), rng.int(600, 1150)],
                default: index % 3 === 0 ? 'spot' : 'process',
                links: Array.makeBy(4, (link) => ({ path: `/assets/press-${index}-${link}.tif`, missing: (index + link) % 11 === 0 })),
            });
            const estimatedBytes = Buffer.byteLength(toJson(page(kilobytes * 5))) + 2;
            const pages = Array.makeBy(Math.max(1, Math.floor((kilobytes * 1024 - 500) / estimatedBytes)), page);
            const body = [
                'function () {',
                '  const pages = [',
                pages.map((entry) => `    ${toJson(entry)}`).join(',\n'),
                '  ];',
                '  return pages.map((page) => {',
                '    const { label, ...metadata } = page;',
                '    const width: number = metadata.bounds?.[2] ?? 0;',
                '    const height = metadata.bounds?.[3] ?? 0;',
                '    const missing = metadata.links.filter(({ missing }) => missing).map(({ path }) => path);',
                '    return { label, default: metadata.default, area: width * height, links: [...missing] };',
                '  });',
                '}',
            ].join('\n');
            const source = ExtendScript.program(body);
            const expected = pages.map(({ label, default: mode, bounds, links }) => ({
                label,
                default: mode,
                area: (bounds?.[2] ?? 0) * (bounds?.[3] ?? 0),
                links: links.filter(({ missing }) => missing).map(({ path }) => path),
            }));
            return [
                BenchmarkCase.async(bench, `extendscript.lower ${kilobytes} KiB preflight script`, {
                    work: () => Effect.runPromise(lower(source)),
                    validate: ({ code, origin }) => {
                        assert.isNotEmpty(parse(code, ES3).body);
                        assert.isTrue(Option.isSome(origin(code.slice(0, code.indexOf('Proof-0')).split('\n').length)));
                    },
                    fingerprint: ({ code, map }) => [code, map],
                }),
                BenchmarkCase.async(bench, `extendscript.lower+shim+host ${kilobytes} KiB preflight script`, {
                    work: () => Effect.runPromise(lower(source).pipe(Effect.map(({ code }) => ExtendScript.wrap(code, fragments)))),
                    validate: (script) => {
                        assert.strictEqual(parse(script, ES3).body.length, 1);
                        assert.deepStrictEqual(decodeReply(decodeURIComponent(decodeEscaped(runInNewContext(script)))), { _tag: 'Value', value: { result: expected } });
                    },
                }),
            ];
        });
        await Oracle.scale(bench, rows);
    });
});
