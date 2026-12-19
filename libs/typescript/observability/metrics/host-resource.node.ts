import { arch, cpus, hostname, networkInterfaces, platform, release, type, userInfo, version } from 'node:os';
import { basename } from 'node:path';
import process from 'node:process';
import { isatty } from 'node:tty';
import { TELEMETRY_SDK_LANGUAGE_VALUE_NODEJS } from '@opentelemetry/semantic-conventions';
import {
    ATTR_HOST_ARCH,
    ATTR_HOST_CPU_MODEL_NAME,
    ATTR_HOST_IP,
    ATTR_HOST_MAC,
    ATTR_HOST_NAME,
    ATTR_OS_DESCRIPTION,
    ATTR_OS_NAME,
    ATTR_OS_TYPE,
    ATTR_OS_VERSION,
    ATTR_PROCESS_COMMAND,
    ATTR_PROCESS_COMMAND_ARGS,
    ATTR_PROCESS_COMMAND_LINE,
    ATTR_PROCESS_EXECUTABLE_NAME,
    ATTR_PROCESS_EXECUTABLE_PATH,
    ATTR_PROCESS_INTERACTIVE,
    ATTR_PROCESS_OWNER,
    ATTR_PROCESS_PARENT_PID,
    ATTR_PROCESS_PID,
    ATTR_PROCESS_RUNTIME_NAME,
    ATTR_PROCESS_RUNTIME_VERSION,
    HOST_ARCH_VALUE_AMD64,
    HOST_ARCH_VALUE_ARM32,
    HOST_ARCH_VALUE_ARM64,
    HOST_ARCH_VALUE_PPC64,
    HOST_ARCH_VALUE_S390X,
    HOST_ARCH_VALUE_X86,
    OS_TYPE_VALUE_AIX,
    OS_TYPE_VALUE_DARWIN,
    OS_TYPE_VALUE_FREEBSD,
    OS_TYPE_VALUE_LINUX,
    OS_TYPE_VALUE_NETBSD,
    OS_TYPE_VALUE_OPENBSD,
    OS_TYPE_VALUE_SOLARIS,
    OS_TYPE_VALUE_WINDOWS,
} from '@opentelemetry/semantic-conventions/incubating';
import { Array, Option, pipe, Record, Result, String } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOST_ARCH: Record.ReadonlyRecord<string, string> = { x64: HOST_ARCH_VALUE_AMD64, ia32: HOST_ARCH_VALUE_X86, arm: HOST_ARCH_VALUE_ARM32, arm64: HOST_ARCH_VALUE_ARM64, ppc64: HOST_ARCH_VALUE_PPC64, s390x: HOST_ARCH_VALUE_S390X };
const OS_TYPE: Record.ReadonlyRecord<string, string> = { aix: OS_TYPE_VALUE_AIX, darwin: OS_TYPE_VALUE_DARWIN, freebsd: OS_TYPE_VALUE_FREEBSD, linux: OS_TYPE_VALUE_LINUX, netbsd: OS_TYPE_VALUE_NETBSD, openbsd: OS_TYPE_VALUE_OPENBSD, sunos: OS_TYPE_VALUE_SOLARIS, win32: OS_TYPE_VALUE_WINDOWS };

// --- [OPERATIONS] ----------------------------------------------------------------------

const nonEmpty = (value: string | undefined): Option.Option<string> => Option.fromUndefinedOr(value).pipe(Option.map(String.trim), Option.filter(String.isNonEmpty));

const hostResource = (options?: { readonly includeCommandArgs?: boolean | undefined; readonly includeNetwork?: boolean | undefined }): Record.ReadonlyRecord<string, string | number | boolean | readonly string[]> => {
    const detectedArch = arch();
    const detectedPlatform = platform();
    const owner = Result.try(() => userInfo().username).pipe(Result.getSuccess, Option.flatMap(nonEmpty));
    const executableName = nonEmpty(basename(process.execPath)).pipe(Option.orElse(() => nonEmpty(process.title)));
    return {
        [ATTR_HOST_ARCH]: HOST_ARCH[detectedArch] ?? detectedArch,
        [ATTR_OS_TYPE]: OS_TYPE[detectedPlatform] ?? detectedPlatform,
        [ATTR_PROCESS_PID]: process.pid,
        [ATTR_PROCESS_PARENT_PID]: process.ppid,
        [ATTR_PROCESS_RUNTIME_NAME]: TELEMETRY_SDK_LANGUAGE_VALUE_NODEJS,
        [ATTR_PROCESS_INTERACTIVE]: isatty(0),
        ...Record.getSomes({
            [ATTR_HOST_NAME]: nonEmpty(hostname()),
            [ATTR_HOST_CPU_MODEL_NAME]: nonEmpty(cpus()[0]?.model),
            [ATTR_OS_VERSION]: nonEmpty(release()),
            [ATTR_OS_NAME]: nonEmpty(type()),
            [ATTR_OS_DESCRIPTION]: nonEmpty(version()),
            [ATTR_PROCESS_EXECUTABLE_NAME]: executableName,
            [ATTR_PROCESS_EXECUTABLE_PATH]: nonEmpty(process.execPath),
            [ATTR_PROCESS_COMMAND]: nonEmpty(process.argv[1]),
            [ATTR_PROCESS_RUNTIME_VERSION]: nonEmpty(process.versions.node),
            [ATTR_PROCESS_OWNER]: owner,
        }),
        ...(options?.includeNetwork === true &&
            pipe(
                Record.values(networkInterfaces()).flatMap((group) => (group ?? []).filter((entry) => !entry.internal)),
                (entries) =>
                    Record.getSomes({
                        [ATTR_HOST_IP]: Option.liftPredicate(Array.dedupe(entries.map((entry) => entry.address).filter(String.isNonEmpty)), Array.isReadonlyArrayNonEmpty),
                        [ATTR_HOST_MAC]: Option.liftPredicate(Array.dedupe(entries.map((entry) => entry.mac).filter((mac) => String.isNonEmpty(mac) && mac !== '00:00:00:00:00:00')), Array.isReadonlyArrayNonEmpty),
                    }),
            )),
        ...(options?.includeCommandArgs === true && pipe([process.execPath, ...process.execArgv, ...process.argv.slice(1)], (args) => ({ [ATTR_PROCESS_COMMAND_ARGS]: args, [ATTR_PROCESS_COMMAND_LINE]: args.join(' ') }))),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { hostResource };
