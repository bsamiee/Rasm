import { existsSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, extname, join, posix, relative, resolve } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import type { RawTsconfigJsonCache, walkTsconfigExtendsChain } from '@nx/js/internal';
import { Array, Option, Schema } from 'effect';
import { paths } from '#/workspace/paths';

// --- [MODELS] --------------------------------------------------------------------------

class TsconfigJson extends Schema.Opaque<TsconfigJson>()(
    Schema.Struct({
        files: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
        include: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        compilerOptions: Schema.optionalKey(Schema.Struct({ noEmit: Schema.Boolean.pipe(Schema.optionalKey) })),
        references: Schema.Struct({ path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readTsconfigEmit = (workspaceRoot: string, root: string, jsonCache: RawTsconfigJsonCache = new Map()): { readonly emitting: boolean; readonly sources: readonly string[]; readonly installed: readonly string[] } => {
    const base = paths.normalizeRoot(root);
    const entry = posix.join(base, 'tsconfig.json');
    const packageDir = resolve(workspaceRoot, base);
    const entryAbs = resolve(packageDir, 'tsconfig.json');
    if (!existsSync(entryAbs)) {
        return { emitting: false, sources: [escapeGlob(entry)], installed: [] };
    }
    const load: (id: '@nx/js/internal') => { readonly walkTsconfigExtendsChain: typeof walkTsconfigExtendsChain } = createRequire(import.meta.url);
    const seen = new Set<string>();
    const sources: string[] = [];
    const installed: string[] = [];
    const record = (file: string) => {
        const rel = paths.relativize(workspaceRoot, file);
        if (paths.isWorkspacePath(rel)) {
            sources.push(escapeGlob(rel));
            return;
        }
        installed.push(file);
    };
    const visit = (configAbs: string): boolean => {
        if (seen.has(configAbs)) {
            return false;
        }
        seen.add(configAbs);
        record(configAbs);
        const chain: TsconfigJson[] = [];
        load('@nx/js/internal').walkTsconfigExtendsChain(
            configAbs,
            (at, rawJson) => {
                record(at);
                chain.push(Schema.decodeUnknownOption(TsconfigJson)(rawJson).pipe(Option.getOrElse(() => ({}))));
                return 'continue';
            },
            { jsonCache },
        );
        const [own] = chain;
        const isSolution = own !== undefined && own.files?.length === 0 && own.include === undefined;
        const noEmit = Array.findFirst(chain, ({ compilerOptions }) => compilerOptions?.noEmit !== undefined).pipe(Option.flatMapNullishOr(({ compilerOptions }) => compilerOptions?.noEmit));
        const selfEmitting = !isSolution && !Option.contains(noEmit, true);
        const refsEmitting = (own?.references ?? [])
            .map(({ path }) => resolve(dirname(configAbs), extname(path) === '.json' ? path : join(path, 'tsconfig.json')))
            .filter((refAbs) => paths.isContained(relative(packageDir, refAbs)))
            .map(visit)
            .some(Boolean);
        return selfEmitting || refsEmitting;
    };
    return { emitting: visit(entryAbs), sources: Array.dedupe(sources), installed: Array.dedupe(installed) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { readTsconfigEmit };
