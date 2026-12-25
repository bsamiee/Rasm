import { join } from 'node:path';
import { runInNewContext } from 'node:vm';
import { layer } from '@effect/platform-node/NodeServices';
import { Workload } from '@rasm/bench/workload';
import { bundleScript } from '@rasm/extendscript/bundle-script';
import { ExtendScript } from '@rasm/extendscript/script';
import { parse } from 'acorn';
import { Array, Effect, FileSystem, Option, Schema } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Json = Schema.fromJsonString(Schema.Unknown);

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeJson = Schema.encodeSync(Json);
const decodeJson = Schema.decodeUnknownSync(Json);

const parseEs3 = (code: string) => parse(code, { ecmaVersion: 3, allowReserved: 'never', preserveParens: true }).body;

// --- [FIXTURES] ------------------------------------------------------------------------

const SUMMARY = [
    'pages.map((page) => {',
    '    const { label, ...metadata } = page;',
    '    const width: number = metadata.bounds?.[2] ?? 0;',
    '    const height = metadata.bounds?.[3] ?? 0;',
    '    const missing = metadata.links.filter(({ missing }) => missing).map(({ path }) => path);',
    '    return { label, default: metadata.default, area: width * height, links: [...missing] };',
    '});',
].join('\n');

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/extendscript', () => {
    it('TypeScript lowered to ES3 and bundled', ({ bench, random }) =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const folder = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-extendscript-' });
            const engine = new ExtendScript();
            const inputs = Array.map(Array.make(30, 300), (count) => {
                const source = random.fork(`pages ${count}`);
                const pages = Array.makeBy(count, (index) => ({
                    label: `Proof-${index} — Packaging`,
                    bounds: index % 13 === 0 ? undefined : [0, 0, source.int(400, 850), source.int(600, 1150)],
                    default: index % 3 === 0 ? 'spot' : 'process',
                    links: Array.makeBy(4, (link) => ({ path: `/assets/press-${index}-${link}.tif`, missing: (index + link) % 11 === 0 })),
                }));
                return [
                    count,
                    {
                        declaration: `const pages = [\n${pages.map((page) => encodeJson(page)).join(',\n')}\n];`,
                        expected: pages.map(({ label, default: mode, bounds, links }) => ({ label, default: mode, area: (bounds?.[2] ?? 0) * (bounds?.[3] ?? 0), links: links.flatMap(({ path, missing }) => (missing ? [path] : [])) })),
                    },
                ] as const;
            });
            const services = yield* Effect.context();
            const run = Effect.runPromiseWith(services);
            const [pages, largest] = Array.lastNonEmpty(inputs);
            const entry = join(folder, 'pages.ts');
            yield* fs.writeFileString(entry, `${largest.declaration}\nexport const summarize = () => ${SUMMARY}`);
            yield* Effect.promise(async () => {
                await Workload.measure(bench, inputs, (workload) => [
                    workload('ExtendScript.compile pages', {
                        work: ({ declaration }) => run(engine.compile(`${declaration}\nreturn ${SUMMARY}`)),
                        verify: (script, { expected }) => {
                            assert.deepStrictEqual(script.source.line(script.source.text.slice(0, script.source.text.indexOf('Proof-0')).split('\n').length), Option.some(2));
                            assert.lengthOf(parseEs3(script.source.text), 1);
                            assert.deepStrictEqual<unknown>(Effect.runSyncWith(services)(script.decode(Schema.Json)(runInNewContext(script.source.text))), Option.some(expected));
                        },
                        digest: ({ source }) => [source.text],
                    }),
                ]);
                await Workload.measure(bench, [[pages, largest]], (workload) => [
                    workload('bundleScript pages', {
                        work: () => run(bundleScript([entry], 'script')),
                        verify: (code, { expected }) => {
                            assert.isNotEmpty(parseEs3(code));
                            assert.deepStrictEqual(decodeJson(runInNewContext(`${code}\nJSON.stringify(script.summarize());`)), expected);
                        },
                    }),
                ]);
            });
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
