import { basename, dirname, join } from 'node:path';
import { run } from '@rasm/process/child/run';
import { Effect, FileSystem, Record } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const FRAMEWORKS = ['CoreFoundation', 'CoreGraphics', 'IOKit', 'Security'] as const;
const SANITIZED = { env: Record.fromIterableWith(['CC', 'CXX', 'CFLAGS', 'CXXFLAGS', 'LDFLAGS', 'CPATH', 'CPLUS_INCLUDE_PATH', 'SDKROOT'], (name) => [name, undefined] as const) };

// --- [OPERATIONS] ----------------------------------------------------------------------

const sdk = Effect.fnUntraced(function* ({ flags, headers, library, probe }: Readonly<Record<'flags' | 'headers' | 'library' | 'probe', string>>, stage: string) {
    const fs = yield* FileSystem.FileSystem;
    const program = join(stage, 'probe');
    const stripped = join(stage, 'sdk', basename(library));
    yield* run(['xcrun', '--sdk', 'macosx', 'clang++', `@${flags}`, ...FRAMEWORKS.flatMap((name) => ['-framework', name]), library, `-Wl,-rpath,${dirname(library)}`, '-o', program, probe], { ...SANITIZED, cwd: dirname(flags) });
    const { stdout } = yield* run([program], SANITIZED);
    yield* fs.makeDirectory(dirname(stripped));
    yield* run(['strip', '-x', '-o', stripped, library], SANITIZED);
    yield* run(['codesign', '--force', '--sign', '-', stripped], SANITIZED);
    const included = yield* Effect.flatMap(
        fs.glob('*.{h,modulemap}', { root: headers }),
        Effect.forEach((name) => Effect.map(fs.readFile(join(headers, name)), (bytes) => [`include/${name}`, bytes] as const)),
    );
    return { 'bindings.ts': stdout, ...Record.fromEntries(included) };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default { sdk: [{ flags: './compile_flags.txt', headers: 'DarwinExportsABI', library: 'DarwinExports:build/libDarwinExports.dylib', probe: './sdk.cpp' }, sdk] };
