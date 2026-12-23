import { homedir, userInfo } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import process, { platform } from 'node:process';
import { parseArgs } from 'node:util';
import { type ExecutorContext, hashArray } from '@nx/devkit';
import { ExitError } from '@rasm/process/errors';
import { Array, Cause, Clock, Config, Console, Effect, Fiber, FileSystem, Option, Predicate, Record, Schema, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner, CommandLine } from 'effect/process';
import type { executor } from '#/executor';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNELS = { containers: /^(?:docker|testcontainers)_/iv, display: /^(?:dbus_session_bus_address|display|wayland_display|xauthority)$/iv, gpu: /^(?:metal|mtl)_/iv };
const HOST_CHANNELS: Record.ReadonlyRecord<string, readonly (typeof Channel.Type)[]> = { appkit: ['display'], blender: ['gpu'], metal: ['gpu', 'display'], rhino: ['profile', 'display'], vision: ['gpu'], wpf: ['display'] };
const PRIVATE =
    /^(?:appdata$|baggage$|bash_env$|browser$|cffixed_user_home$|chrome_(?:config_home|user_data_dir)|dbus_|dotnet_cli_home$|env$|firefox_profile|git_(?:askpass|ssh)|gnupghome$|gpg|home$|homedrive$|homepath$|host_(?:application_support|user_home)$|launchd_|localappdata$|moz_profile|npm_config_userconfig$|nx_run_directory$|onepassword_|op_|pythonuserbase$|securitysessionid$|ssh_|temp$|tmp$|tmpdir$|trace(?:parent|state)$|userprofile$|vscode_|xdg_|zdotdir$|__cf_user_text_encoding)/iv;
const RUN = { variable: 'NX_RUN_DIRECTORY', intervals: 'intervals' } as const;
// Keep the shared seed in the nonnegative signed 32-bit range supported by every runner
const SEED_BITS = 31;

// --- [TYPES] ---------------------------------------------------------------------------

const Channel = Schema.Literals(['containers', 'display', 'gpu', 'profile']);
const Sampling = Schema.Struct({ environment: Schema.optionalKey(Schema.NonEmptyString), flags: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) });
const Toolchain = Schema.Struct({ variable: Schema.NonEmptyString, links: Schema.NonEmptyArray(Schema.NonEmptyString), copies: Schema.NonEmptyArray(Schema.NonEmptyString) });
const Interval = Schema.TaggedUnion({
    Batch: { id: Schema.NonEmptyString, tasks: Schema.Array(Schema.String), startTime: Schema.Finite, endTime: Schema.optionalKey(Schema.Finite) },
    Process: { id: Schema.NonEmptyString, task: Schema.String, command: Schema.String, startTime: Schema.Finite, endTime: Schema.Finite, exit: Schema.optionalKey(ExitError.fields.reason) },
});
const Policy = Schema.Struct({ sampling: Schema.optionalKey(Sampling), toolchain: Schema.optionalKey(Toolchain), fresh: Schema.optionalKey(Schema.Literal(true)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePolicy = Schema.decodeUnknownEffect(Policy);
const decodeChannels = Schema.decodeUnknownEffect(Schema.Array(Channel));
const decodeSeed = Schema.decodeUnknownEffect(Schema.Union([Schema.Int, Schema.FiniteFromString]).check(Schema.isInt(), Schema.isBetween({ minimum: 0, maximum: 2 ** SEED_BITS - 1 })));
const decodeHash = Schema.decodeUnknownEffect(Schema.BigIntFromString);
const encodeInterval = Schema.encodeEffect(Schema.fromJsonString(Interval));

const record = Effect.fnUntraced(
    function* (interval: typeof Interval.Type) {
        const [fs, directory] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.NonEmptyString(RUN.variable))]);
        yield* Option.match(directory, { onNone: () => Effect.void, onSome: (run) => Effect.flatMap(encodeInterval(interval), (text) => fs.writeFileString(join(run, RUN.intervals, `${interval.id}.json`), text)) });
    },
    Effect.catchCause((cause) => Effect.logWarning('interval not recorded', cause)),
);

const words = (command: ChildProcess.Command): readonly CommandLine.Word[] => (ChildProcess.isPipedCommand(command) ? [...words(command.left), '|', ...words(command.right)] : [command.command, ...command.args]);

const observed = Effect.fnUntraced(function* (task: string) {
    const [inherited, services] = yield* Effect.all([ChildProcessSpawner.ChildProcessSpawner, Effect.context<FileSystem.FileSystem | SecureRandom.SecureRandom>()]);
    return ChildProcessSpawner.make(
        Effect.fnUntraced(function* (command) {
            const startTime = yield* Clock.currentTimeMillis;
            const handle = yield* inherited.spawn(command);
            const exited = yield* Effect.forkScoped(Effect.all([Effect.option(handle.exitStatus), Clock.currentTimeMillis]));
            yield* Effect.addFinalizer(
                Effect.fnUntraced(function* () {
                    const running = yield* Effect.orElseSucceed(handle.isRunning, () => true);
                    const [exit, endTime] = yield* running ? Effect.all([Effect.succeedNone, Clock.currentTimeMillis]) : Fiber.join(exited);
                    const id = yield* SecureRandom.SecureRandom.use(({ uuidV7 }) => uuidV7());
                    yield* record({ _tag: 'Process', id, task, command: command.pipe(words, CommandLine.display), startTime, endTime, ...Record.getSomes({ exit }) });
                }, Effect.provideContext(services)),
            );
            return handle;
        }),
    );
});

const freshSeed = (id: string) => SecureRandom.SecureRandom.use((random) => random.intBetween(0, 2 ** SEED_BITS, { halfOpen: true })).pipe(Effect.tap((value) => Console.log(`${id} seed ${value}`)));

const taskSeed = Effect.fnUntraced(function* (id: string, context: ExecutorContext) {
    const graph = yield* Effect.fromNullishOr(context.taskGraph);
    const task = yield* Effect.fromOption(Record.get(graph.tasks, id), () => new Cause.NoSuchElementError(`Missing Nx task ${id}`));
    return yield* UndefinedOr.match(task.hash, { onDefined: (hash) => Effect.map(decodeHash(hashArray([hash])), (value) => Number(BigInt.asUintN(SEED_BITS, value))), onUndefined: () => freshSeed(id) });
});

const spawner = Effect.fnUntraced(function* (inherited: ChildProcessSpawner.ChildProcessSpawner['Service'], channels: readonly (typeof Channel.Type)[], seeded: Record.ReadonlyRecord<string, string>, toolchain: typeof Toolchain.Type | undefined) {
    const fs = yield* FileSystem.FileSystem;
    const tmp = yield* fs.makeTempDirectoryScoped();
    const home = join(tmp, 'home');
    yield* Effect.forEach(platform === 'darwin' ? ['Library/Application Support', 'Documents', 'Downloads'] : ['.'], (folder) => fs.makeDirectory(join(home, folder), { recursive: true }), { discard: true });
    yield* UndefinedOr.match(toolchain, {
        onUndefined: () => Effect.void,
        onDefined: ({ variable, links, copies }) => {
            const source = process.env[variable] ?? homedir();
            const place = (patterns: typeof links, write: typeof fs.symlink) =>
                Effect.flatMap(
                    fs.glob(patterns, { root: source }),
                    Effect.forEach((at) => fs.makeDirectory(dirname(join(home, at)), { recursive: true }).pipe(Effect.andThen(write(join(source, at), join(home, at)))), { discard: true }),
                );
            return Effect.andThen(place(links, fs.symlink), place(copies, fs.copyFile));
        },
    });
    const excluded = Record.collect(CHANNELS, (channel, pattern) => (channels.includes(channel) ? [] : [pattern])).flat();
    const allowed = (name: string) => !PRIVATE.test(name) && !excluded.some((pattern) => pattern.test(name));
    const owner = platform === 'darwin' && channels.includes('profile') ? userInfo().homedir : undefined;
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
        ...(channels.includes('containers') && { DOCKER_CONFIG: resolve(process.env['DOCKER_CONFIG'] ?? join(homedir(), '.docker')) }),
        ...(owner !== undefined && { HOST_USER_HOME: owner, HOST_APPLICATION_SUPPORT: join(owner, 'Library', 'Application Support') }),
    };
    const ambient = Record.filter(process.env, (_, name) => allowed(name));
    const own = (command: ChildProcess.Command): ChildProcess.Command =>
        ChildProcess.isPipedCommand(command)
            ? own(command.left).pipe(ChildProcess.pipeTo(own(command.right), command.options))
            : ChildProcess.make(command.command, command.args, {
                  ...Struct.omit(command.options, ['env', 'extendEnv']),
                  env: { ...((command.options.extendEnv === true || command.options.env === undefined) && ambient), ...environment, ...Record.filter(command.options.env ?? {}, (value, name) => allowed(name) || value !== process.env[name]), ...seeded },
              });
    return ChildProcessSpawner.make((command) => inherited.spawn(own(command)));
});

const Launch = {
    Channel,
    Interval,
    RUN,
    Sampling,
    Toolchain,
    batch: Effect.fnUntraced(function* (tasks: readonly string[]) {
        const [id, startTime] = yield* Effect.all([SecureRandom.SecureRandom.use(({ uuidV7 }) => uuidV7()), Clock.currentTimeMillis]);
        const opened = Interval.cases.Batch.make({ id, tasks, startTime });
        yield* Effect.acquireRelease(record(opened), () => Effect.flatMap(Clock.currentTimeMillis, (endTime) => record({ ...opened, endTime })));
    }),
    prepare: Effect.fnUntraced(function* ({ id, target, project, context, words, seed: override }: Parameters<Parameters<ReturnType<typeof executor>['with']>[0]['prepare']>[0]) {
        const declared = project.data.targets?.[target];
        const raw: unknown = declared?.metadata?.['launch'];
        const inherited = yield* observed(id);
        return yield* raw === undefined
            ? Effect.succeed({ spawner: inherited, seed: undefined, channels: undefined, words })
            : Effect.gen(function* () {
                  const policy = yield* decodePolicy(raw);
                  const host: unknown = project.data.metadata?.['host'];
                  const variant = context.taskGraph?.tasks[id]?.target.configuration ?? context.configurationName;
                  const configuration: unknown = variant === undefined ? undefined : declared?.configurations?.[variant];
                  const extra = yield* Effect.forEach([project.data.metadata, declared?.options, configuration], (source: unknown) => (Predicate.hasProperty(source, 'channels') ? decodeChannels(source.channels) : Effect.succeed([])));
                  const channels = Array.dedupe([...extra.flat(), ...(Predicate.isString(host) ? Option.getOrElse(Record.get(HOST_CHANNELS, host), () => []) : [])]);
                  return yield* UndefinedOr.match(policy.sampling, {
                      onUndefined: () => Effect.map(spawner(inherited, channels, {}, policy.toolchain), (made) => ({ spawner: made, seed: undefined, channels, words })),
                      onDefined: Effect.fnUntraced(function* ({ flags = [], environment }) {
                          const { tokens, values } = parseArgs({ args: [...words], options: { seed: { type: 'string' } }, strict: false, tokens: true });
                          const stated = new Set(tokens.flatMap((token) => (token.kind === 'option' && token.name === 'seed' ? Array.range(token.index, token.index + Number(token.inlineValue === false)) : [])));
                          const seed = yield* policy.fresh === true ? freshSeed(id) : UndefinedOr.match(override ?? values.seed, { onUndefined: () => taskSeed(id, context), onDefined: decodeSeed });
                          const seeded = UndefinedOr.match(environment, { onUndefined: Record.empty<string, string>, onDefined: (name) => ({ [name]: String(seed) }) });
                          return { spawner: yield* spawner(inherited, channels, seeded, policy.toolchain), seed, channels, words: [...flags.map((flag) => `${flag}=${seed}`), ...words.filter((_, index) => !stated.has(index))] };
                      }),
                  });
              });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Launch };
