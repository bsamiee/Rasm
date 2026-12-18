import { randomInt } from 'node:crypto';
import { userInfo } from 'node:os';
import { isAbsolute, join } from 'node:path';
import process, { platform } from 'node:process';
import { type ExecutorContext, hashArray, type ProjectGraphProjectNode } from '@nx/devkit';
import { Array, Cause, Console, Effect, FileSystem, Option, Predicate, Record, Schema, UndefinedOr } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

const Channel = Schema.Literals(['containers', 'display', 'gpu', 'profile']);
const Sampling = Schema.Struct({ environment: Schema.optionalKey(Schema.NonEmptyString), flags: Schema.optionalKey(Schema.Array(Schema.NonEmptyString)) });
const Policy = Schema.Struct({ suite: Schema.optionalKey(Schema.NonEmptyString), sampling: Schema.optionalKey(Sampling), fresh: Schema.optionalKey(Schema.Literal(true)) });
const decodePolicy = Schema.decodeUnknownEffect(Policy);
const decodeChannels = Schema.decodeUnknownEffect(Schema.Array(Channel));

// Keep the shared seed in the nonnegative signed 32-bit range supported by every runner.
const SEED_BITS = 31;
const decodeSeed = Schema.decodeUnknownEffect(Schema.Union([Schema.Int, Schema.NumberFromString]).check(Schema.isInt(), Schema.isBetween({ minimum: 0, maximum: 2 ** SEED_BITS - 1 })));
const decodeHash = Schema.decodeUnknownEffect(Schema.BigIntFromString);

// --- [CONSTANTS] -----------------------------------------------------------------------

const HOST_CHANNELS: Record.ReadonlyRecord<string, readonly (typeof Channel.Type)[]> = { appkit: ['display'], blender: ['gpu'], metal: ['gpu', 'display'], rhino: ['profile', 'display'], wpf: ['display'] };
const CHANNELS = {
    containers: /^(?:DOCKER|TESTCONTAINERS)_/iv,
    display: /^(?:DISPLAY|WAYLAND_DISPLAY|XAUTHORITY|DBUS_SESSION_BUS_ADDRESS)$/iv,
    gpu: /^(?:MTL|METAL)_/iv,
};
const PRIVATE = /^(?:HOME$|HOST_APPLICATION_SUPPORT$|USERPROFILE$|HOMEDRIVE$|HOMEPATH$|APPDATA$|LOCALAPPDATA$|CFFIXED_USER_HOME$|TMPDIR$|TMP$|TEMP$|XDG_|SSH_|GIT_(?:SSH|ASKPASS)|GPG|GNUPGHOME$|OP_|ONEPASSWORD_|BROWSER$|CHROME_(?:USER_DATA_DIR|CONFIG_HOME)|MOZ_PROFILE|FIREFOX_PROFILE|VSCODE_|__CF_USER_TEXT_ENCODING|DBUS_|LAUNCHD_|SECURITYSESSIONID$|DOTNET_CLI_HOME$|NPM_CONFIG_USERCONFIG$|PYTHONUSERBASE$|ZDOTDIR$|BASH_ENV$|ENV$)/iv;

// HOME does not isolate login-session services or Unix sockets. Bind user paths as parameters, never as profile source.
const SANDBOX = `(version 1)
(allow default)
(deny mach-lookup
    (global-name-prefix "com.apple.pasteboard")
    (local-name "com.apple.CFPasteboardClient")
    (global-name-prefix "com.apple.coreservices.uasharedpasteboard")
    (global-name "com.apple.coreservices.uauseractivitypasteboardclient.xpc")
    (global-name-prefix "com.apple.pbs")
    (global-name-prefix "com.apple.securityd")
    (global-name "com.apple.security.KeychainStasher")
    (global-name "com.apple.security.cloudkeychainproxy3")
    (global-name "com.apple.security.sfkeychainserver")
    (global-name "com.apple.keychainsharingmessagingd")
    (global-name "com.apple.SecurityServer")
    (global-name-prefix "com.apple.secd")
    (global-name-prefix "com.1password.")
    (global-name-prefix "com.agilebits."))
(define (owner path) (subpath (string-append (param "OWNER") path)))
(deny file-read* file-write*
    (owner "/Library/Keychains")
    (owner "/Library/Group Containers")
    (owner "/Library/Preferences")
    (owner "/Library/Containers")
    (owner "/Library/Cookies")
    (owner "/Library/Safari")
    (owner "/Library/Application Support/Google")
    (owner "/Library/Application Support/BraveSoftware")
    (owner "/Library/Application Support/Microsoft Edge")
    (owner "/Library/Application Support/Arc")
    (owner "/Library/Application Support/Chromium")
    (owner "/Library/Application Support/Firefox")
    (owner "/Library/Application Support/1Password")
    (owner "/.ssh") (owner "/.gnupg") (owner "/.config") (owner "/.1password"))
(deny file-write* (owner "/Library/Application Support"))
(deny network-outbound
    (remote unix-socket (owner "/Library/Group Containers"))
    (remote unix-socket (owner "/Library/Containers"))
    (remote unix-socket (owner "/.1password"))
    (remote unix-socket (owner "/.ssh"))
    (remote unix-socket (owner "/.gnupg"))
    (remote unix-socket (path-regex #"/com.apple.launchd.[^/]+/Listeners$")))`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const taskSeed = Effect.fnUntraced(function* (id: string, context: ExecutorContext) {
    const graph = yield* Effect.fromNullishOr(context.taskGraph);
    const task = yield* Effect.fromOption(Record.get(graph.tasks, id), () => new Cause.NoSuchElementError(`Missing Nx task ${id}`));
    const hash = task.hash ?? (yield* Effect.promise(async () => {
        const { createTaskHasher } = await import('nx/src/hasher/create-task-hasher');
        return (await createTaskHasher(context.projectGraph, context.nxJsonConfiguration).hashTask(task, graph, process.env, context.root)).value;
    }));
    return Number(BigInt.asUintN(SEED_BITS, yield* decodeHash(hashArray([hash]))));
});

const spawner = Effect.fnUntraced(function* (channels: readonly (typeof Channel.Type)[], seeded: Record.ReadonlyRecord<string, string>) {
    const [fs, inherited] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
    const tmp = yield* fs.makeTempDirectoryScoped();
    const home = join(tmp, 'home');
    yield* fs.makeDirectory(home);
    const excluded = Record.collect(CHANNELS, (channel, pattern) => channels.includes(channel) ? [] : [pattern]).flat();
    const allowed = (name: string) => !PRIVATE.test(name) && !excluded.some((pattern) => pattern.test(name));
    const owner = platform === 'darwin' ? userInfo().homedir : undefined;
    const environment = {
        HOME: home,
        USERPROFILE: home,
        CFFIXED_USER_HOME: home,
        APPDATA: home,
        LOCALAPPDATA: home,
        TMPDIR: tmp,
        TMP: tmp,
        TEMP: tmp,
        BROWSER: 'true',
        ...(owner !== undefined && channels.includes('profile') && { HOST_APPLICATION_SUPPORT: join(owner, 'Library', 'Application Support') }),
    };
    const ambient = Record.filter(process.env, (_, name) => allowed(name));
    const agents = [process.env['SSH_AUTH_SOCK'], process.env['GPG_AGENT_INFO']?.split(':')[0]].filter(Predicate.isString).filter(isAbsolute);
    const profile = [
        SANDBOX,
        ...agents.map((_, index) => `(deny network-outbound (remote unix-socket (path-literal (param "AGENT${index}"))))`),
        ...(channels.includes('containers') ? [] : ['(deny network-outbound (remote unix-socket (owner "/.docker")) (remote unix-socket (path-literal "/private/var/run/docker.sock")))']),
        ...(channels.includes('display') ? [] : ['(deny appleevent-send lsopen)', '(deny mach-lookup (global-name-prefix "com.apple.windowserver") (global-name-prefix "com.apple.lsd.") (global-name-prefix "com.apple.coreservices.launchservicesd"))']),
        ...(channels.includes('profile') ? [] : ['(deny file-read* (owner "/Library/Application Support"))']),
    ].join('\n');
    const prefix = owner === undefined ? undefined : ChildProcess.prefix('/usr/bin/sandbox-exec', ['-D', `OWNER=${owner}`, ...agents.flatMap((socket, index) => ['-D', `AGENT${index}=${socket}`]), '-p', profile]);
    const own = (command: ChildProcess.Command): ChildProcess.Command => {
        if (ChildProcess.isPipedCommand(command)) return ChildProcess.pipeTo(own(command.left), own(command.right), command.options);
        const { env, extendEnv, ...options } = command.options;
        const base = extendEnv === true || env === undefined ? ambient : {};
        const stated = Record.filter(env ?? {}, (value, name) => allowed(name) || value !== process.env[name]);
        const child = ChildProcess.make(command.command, command.args, { ...options, env: { ...base, ...environment, ...stated, ...seeded } });
        return prefix === undefined ? child : prefix(child);
    };
    return ChildProcessSpawner.make((command) => inherited.spawn(own(command)));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Launch = {
    Channel,
    Sampling,
    prepare: Effect.fnUntraced(function* (context: ExecutorContext, project: ProjectGraphProjectNode, target: string, id: string, override: unknown) {
        const declared = project.data.targets?.[target];
        const raw = declared?.metadata?.['launch'];
        const inherited = yield* ChildProcessSpawner.ChildProcessSpawner;
        if (raw === undefined) return { spawner: inherited, seed: undefined, flags: [], channels: undefined };
        const policy = yield* decodePolicy(raw);
        const host = project.data.metadata?.['host'];
        const variant = context.taskGraph?.tasks[id]?.target.configuration ?? context.configurationName;
        const configuration: unknown = variant === undefined ? undefined : declared?.configurations?.[variant];
        const suite: unknown = policy.suite === undefined ? undefined : project.data.targets?.[policy.suite]?.options;
        const sources: readonly unknown[] = [suite, declared?.options, configuration];
        const extra = yield* Effect.forEach(sources, (source) => Predicate.hasProperty(source, 'channels') ? decodeChannels(source.channels) : Effect.succeed([]));
        const channels = Array.dedupe([...extra.flat(), ...(Predicate.isString(host) ? Option.getOrElse(Record.get(HOST_CHANNELS, host), () => []) : [])]);
        if (policy.sampling === undefined) return { spawner: yield* spawner(channels, {}), seed: undefined, flags: [], channels };
        const seed = yield* policy.fresh === true
            ? Effect.sync(() => randomInt(2 ** SEED_BITS)).pipe(Effect.tap((value) => Console.log(`${id} seed ${value}`)))
            : override === undefined ? taskSeed(id, context) : decodeSeed(override);
        const flags = (policy.sampling.flags ?? []).map((flag) => `${flag}=${seed}`);
        const seeded = UndefinedOr.match(policy.sampling.environment, { onUndefined: Record.empty<string, string>, onDefined: (name) => ({ [name]: String(seed) }) });
        return { spawner: yield* spawner(channels, seeded), seed, flags, channels };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Launch };
