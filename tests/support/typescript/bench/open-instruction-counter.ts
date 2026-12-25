import { Buffer } from 'node:buffer';
import { DynamicLibrary } from 'node:ffi';
import { arch, platform } from 'node:process';
import { Option, Record } from 'effect';
import { assert } from 'vitest';

// --- [VALUES] --------------------------------------------------------------------------

const PERF_EVENT_OPEN = { x64: 298n, arm64: 241n } as const;
const PERF = { instructions: 1n, inherit: 1n << 1n, excludeKernel: 1n << 5n, excludeHypervisor: 1n << 6n } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const openInstructionCounter = (): Option.Option<() => number> =>
    Option.gen(function* () {
        const call = yield* Option.filter(Record.get<string, bigint>(PERF_EVENT_OPEN, arch), () => platform === 'linux');
        const libc = new DynamicLibrary('libc.so.6');
        const syscall = libc.getFunction('syscall', { arguments: ['i64', 'pointer', 'i64', 'i64', 'i64', 'i64'], return: 'i64' });
        const read = libc.getFunction('read', { arguments: ['i32', 'pointer', 'u64'], return: 'i64' });
        const attributes = Buffer.alloc(64);
        attributes.writeUInt32LE(attributes.length, 4);
        attributes.writeBigUInt64LE(PERF.instructions, 8);
        attributes.writeBigUInt64LE(PERF.inherit | PERF.excludeKernel | PERF.excludeHypervisor, 40);
        const descriptor = Number(syscall(call, attributes, 0n, -1n, -1n, 0n));
        assert.isAtLeast(descriptor, 0, 'the kernel refuses to count instructions, which takes `sysctl kernel.perf_event_paranoid=2` or lower');
        const count = Buffer.alloc(8);
        return () => {
            assert.strictEqual(Number(read(descriptor, count, BigInt(count.length))), count.length, 'the instruction counter gave no reading');
            return Number(count.readBigUInt64LE());
        };
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { openInstructionCounter };
