import { homedir, userInfo } from 'node:os';
import { dirname, join, resolve, sep } from 'node:path';
import process, { platform } from 'node:process';
import { type ExecutorContext, hashArray, type ProjectGraphProjectNode } from '@nx/devkit';
import { Array, Cause, Console, Effect, FileSystem, Option, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNELS = { containers: /^(?:docker|testcontainers)_/iv, display: /^(?:dbus_session_bus_address|display|wayland_display|xauthority)$/iv, gpu: /^(?:metal|mtl)_/iv };
const PRIVATE =
    /^(?:appdata$|bash_env$|browser$|caller_platform$|cffixed_user_home$|chrome_(?:config_home|user_data_dir)|dbus_|dotnet_cli_home$|env$|firefox_profile|git_(?:askpass|ssh)|gnupghome$|gpg|home$|homedrive$|homepath$|host_(?:application_support|user_home)$|launchd_|localappdata$|moz_profile|navgan_hand_back$|npm_|onepassword_|op_|otel_|pythonuserbase$|securitysessionid$|ssh_|temp$|tmp$|tmpdir$|userprofile$|vscode_|xdg_|zdotdir$|__cf_user_text_encoding)/iv;
const SEED_BITS = 31;

// --- [TYPES] ---------------------------------------------------------------------------

const Channel = Schema.Literals(['containers', 'display', 'gpu', 'profile']);
const RandomSeed = Schema.Struct({ environment: Schema.optionalKey(Schema.NonEmptyString), flags: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) });
const Toolchain = Schema.Struct({ variable: Schema.NonEmptyString, links: Schema.NonEmptyArray(Schema.NonEmptyString), copies: Schema.NonEmptyArray(Schema.NonEmptyString) });
const Policy = Schema.Struct({ randomSeed: Schema.optionalKey(RandomSeed), toolchain: Schema.optionalKey(Toolchain), freshSeed: Schema.optionalKey(Schema.Literal(true)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePolicy = Schema.decodeUnknownEffect(Policy);
const decodeChannels = Schema.decodeUnknownEffect(Schema.Array(Schema.Array(Channel)));
const decodeSeed = Schema.decodeUnknownEffect(Schema.Union([Schema.Int, Schema.FiniteFromString]).check(Schema.isInt(), Schema.isBetween({ minimum: 0, maximum: 2 ** SEED_BITS - 1 })));
const decodeHash = Schema.decodeUnknownEffect(Schema.BigIntFromString);

const deriveSeed = Effect.fnUntraced(function* (id: string, context: ExecutorContext) {
    const graph = yield* Effect.fromNullishOr(context.taskGraph);
    const task = yield* Effect.fromOption(Record.get(graph.tasks, id), () => new Cause.NoSuchElementError(`Missing Nx task ${id}`));
    const hash = task.hash ?? (context.projectName === task.target.project && context.targetName === task.target.target && context.configurationName === task.target.configuration ? process.env['NX_TASK_HASH'] : undefined);
    const digest = yield* Effect.fromOption(Option.fromUndefinedOr(hash).pipe(Option.filter(String.isNonEmpty)), () => new Cause.NoSuchElementError(`Missing Nx hash for ${id}`));
    return Number(BigInt.asUintN(SEED_BITS, yield* decodeHash(hashArray([digest]))));
});

const makeSpawner = Effect.fnUntraced(function* (channels: readonly (typeof Channel.Type)[], seeded: Record.ReadonlyRecord<string, string>, toolchain: typeof Toolchain.Type | undefined) {
    const [fs, inherited] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
    const tmp = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
    const home = join(tmp, 'home');
    yield* Effect.forEach(platform === 'darwin' ? ['Library/Application Support', 'Documents', 'Downloads'] : ['.'], (folder) => fs.makeDirectory(join(home, folder), { recursive: true }), { concurrency: 'unbounded', discard: true });
    yield* UndefinedOr.match(toolchain, {
        onUndefined: () => Effect.void,
        onDefined: ({ variable, links, copies }) => {
            const source = process.env[variable] ?? homedir();
            const place = (patterns: typeof links, write: typeof fs.symlink) =>
                Effect.flatMap(
                    fs.glob(patterns, { root: source }),
                    Effect.forEach((file) => fs.makeDirectory(dirname(join(home, file)), { recursive: true }).pipe(Effect.andThen(write(join(source, file), join(home, file)))), { concurrency: 'unbounded', discard: true }),
                );
            return Effect.all([place(links, fs.symlink), place(copies, fs.copyFile)], { concurrency: 'unbounded', discard: true });
        },
    });
    const excluded = Record.collect(CHANNELS, (channel, pattern) => (channels.includes(channel) ? [] : [pattern])).flat();
    const allowed = (name: string) => !PRIVATE.test(name) && !excluded.some((pattern) => pattern.test(name));
    const owner = platform === 'darwin' && channels.includes('profile') ? userInfo().homedir : undefined;
    const docker = channels.includes('containers')
        ? Option.liftPredicate(process.env['DOCKER_CONFIG'] ?? '', String.hasNonWhitespace).pipe(
              Option.map((path) => resolve(path === '~' || path.startsWith('~/') || path.startsWith(`~${sep}`) ? join(homedir(), path.slice(2)) : path)),
              Option.getOrUndefined,
          )
        : undefined;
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
        DOTNET_CLI_USE_MSBUILD_SERVER: '0',
        ...(docker !== undefined && { DOCKER_CONFIG: docker }),
        ...(owner !== undefined && { HOST_USER_HOME: owner, HOST_APPLICATION_SUPPORT: join(owner, 'Library', 'Application Support') }),
    };
    const withEnvironment = (command: ChildProcess.Command): ChildProcess.Command =>
        ChildProcess.isPipedCommand(command)
            ? withEnvironment(command.left).pipe(ChildProcess.pipeTo(withEnvironment(command.right), command.options))
            : ChildProcess.make(command.command, command.args, {
                  ...Struct.omit(command.options, ['env', 'extendEnv']),
                  env: {
                      ...((command.options.extendEnv === true || command.options.env === undefined) && Record.filter(process.env, (_, name) => allowed(name))),
                      ...environment,
                      ...Record.filter(command.options.env ?? {}, (value, name) => (allowed(name) && !Object.hasOwn(environment, name)) || value !== process.env[name]),
                      ...seeded,
                  },
              });
    return ChildProcessSpawner.make((command) => Effect.suspend(() => inherited.spawn(withEnvironment(command))));
});

const Launch = {
    Channel,
    RandomSeed,
    Toolchain,
    prepare: Effect.fnUntraced(function* ({ id, target, project, context, seed: requestedSeed }: { readonly id: string; readonly target: string; readonly project: ProjectGraphProjectNode; readonly context: ExecutorContext; readonly seed: unknown }) {
        const declared = project.data.targets?.[target];
        const policy = yield* decodePolicy(declared?.metadata?.['launch']);
        const host: unknown = project.data.metadata?.['host'];
        const defaults = context.nxJsonConfiguration.pluginsConfig?.[NxWorkspace.ownManifest.name]?.['hostChannels'];
        const variant = context.taskGraph?.tasks[id]?.target.configuration ?? context.configurationName;
        const configuration: unknown = variant === undefined ? undefined : declared?.configurations?.[variant];
        const inherited = Predicate.isString(host) && Predicate.hasProperty(defaults, host) ? defaults[host] : undefined;
        const groups = [project.data.metadata, declared?.options, configuration, { channels: inherited }].flatMap((settings: unknown) => (Predicate.hasProperty(settings, 'channels') && settings.channels !== undefined ? [settings.channels] : []));
        const channels = Array.dedupe((yield* decodeChannels(groups)).flat());
        return yield* UndefinedOr.match(policy.randomSeed, {
            onUndefined: () => Effect.map(makeSpawner(channels, {}, policy.toolchain), (taskSpawner) => ({ spawner: taskSpawner, seed: undefined, channels, seedArgs: Array.empty<string>() })),
            onDefined: Effect.fnUntraced(function* ({ flags = [], environment }) {
                const seed = yield* policy.freshSeed === true
                    ? SecureRandom.SecureRandom.use((random) => random.intBetween(0, 2 ** SEED_BITS, { halfOpen: true })).pipe(Effect.tap((value) => Console.log(`${id} seed ${value}`)))
                    : UndefinedOr.match(requestedSeed, { onUndefined: () => deriveSeed(id, context), onDefined: decodeSeed });
                const seeded = UndefinedOr.match(environment, { onUndefined: Record.empty<string, string>, onDefined: (name) => ({ [name]: `${seed}` }) });
                return { spawner: yield* makeSpawner(channels, seeded, policy.toolchain), seed, channels, seedArgs: flags.map((flag) => `${flag}=${seed}`) };
            }),
        });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Launch };
