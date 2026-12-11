import { Buffer } from 'node:buffer';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import { ExtendScript } from '@rasm/extendscript/script';
import { bundleScript } from '@rasm/extendscript/vite';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Prng } from '@rasm/testing/bench/prng';
import { Sink } from '@rasm/testing/bench/sink';
import { type Options, parse } from 'acorn';
import { Array, Effect, Number, Option, Schema } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ES3: Options = { ecmaVersion: 3, allowReserved: 'never', preserveParens: true };

// --- [OPERATIONS] ----------------------------------------------------------------------

const lower = (source: string) => ExtendScript.lower(source, 'preflight.ts');
const toJson = Schema.encodeSync(Schema.fromJsonString(Schema.Unknown));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/extendscript compiler pipeline', () => {
    it('lowers press preflight scripts of increasing size to strict ES3 and injects the actual host and compatibility bundles', async ({ bench }) => {
        const [host, shim, sham] = await Promise.all([
            bundleScript.call({ id: import.meta.filename }, '@rasm/extendscript/host.es5', 'host'),
            bundleScript.call({ id: import.meta.filename }, fileURLToPath(import.meta.resolve('es5-shim/es5-shim.js'))),
            bundleScript.call({ id: import.meta.filename }, fileURLToPath(import.meta.resolve('es5-shim/es5-sham.js'))),
        ]);
        const fragments = { host, shim, sham };
        const workloads = [5, 100, 500].map((kilobytes) => {
            const rng = Prng.lcg(2026);
            const page = (index: number) => ({
                label: `Proof-${index} — Packaging`,
                bounds: index % 13 === 0 ? undefined : [0, 0, rng.nextInt(400, 850), rng.nextInt(600, 1150)],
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
            return { kilobytes, source, expected };
        });

        const wrap = (code: string) => ExtendScript.wrap(code, fragments);
        await Promise.all(
            workloads.map(async ({ source, expected, kilobytes }) => {
                const bytes = Buffer.byteLength(source);
                Oracle.verify('extendscript.input.scale', Number.between(bytes, { minimum: kilobytes * 1024 * 0.8, maximum: kilobytes * 1024 * 1.2 }), `${bytes} bytes`);
                const lowered = await Effect.runPromise(lower(source));
                const script = wrap(lowered.code);
                Oracle.verify('extendscript.es3.ast', parse(lowered.code, ES3).body.length > 0 && parse(script, ES3).body.length === 1);
                const proofLine = lowered.code.slice(0, lowered.code.indexOf('Proof-0')).split('\n').length;
                Oracle.verify('extendscript.source-map', Option.isSome(lowered.origin(proofLine)));
                const escaped = Schema.decodeUnknownSync(Schema.String)(runInNewContext(script));
                const decoded = Schema.decodeSync(Schema.fromJsonString(Schema.Json))(decodeURIComponent(escaped));
                expect(decoded).toEqual({ _tag: 'Value', value: { result: expected } });
            }),
        );
        const registrations = workloads.map(({ source, kilobytes }) => [
            bench(`extendscript.lower ${kilobytes} KiB preflight script`, () => Effect.runPromise(lower(source).pipe(Effect.map(({ code }) => Sink.consume(code))))),
            bench(`extendscript.lower+shim+host ${kilobytes} KiB preflight script`, () => Effect.runPromise(lower(source).pipe(Effect.map(({ code }) => Sink.consume(wrap(code)))))),
        ]);
        const results = await bench.compare(...registrations.flat());
        Array.zip(Array.getUnsafe(registrations, 0), Array.getUnsafe(registrations, registrations.length - 1)).forEach((pair) => Oracle.scale(results, pair));
    });
});
