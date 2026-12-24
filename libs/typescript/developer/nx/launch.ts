import { homedir, userInfo } from 'node:os';
import { dirname, join, resolve, sep } from 'node:path';
import process, { platform } from 'node:process';
import { parseArgs } from 'node:util';
import { type ExecutorContext, hashArray, type ProjectGraphProjectNode } from '@nx/devkit';
import { Array, Cause, Console, Effect, FileSystem, Option, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNELS = { containers: /^(?:docker|testcontainers)_/iv, display: /^(?:dbus_session_bus_address|display|wayland_display|xauthority)$/iv, gpu: /^(?:metal|mtl)_/iv };
const PRIVATE =
    /^(?:appdata$|bash_env$|browser$|cffixed_user_home$|chrome_(?:config_home|user_data_dir)|dbus_|dotnet_cli_home$|env$|firefox_profile|git_(?:askpass|ssh)|gnupghome$|gpg|home$|homedrive$|homepath$|host_(?:application_support|user_home)$|launchd_|localappdata$|moz_profile|npm_|onepassword_|op_|otel_|pythonuserbase$|securitysessionid$|ssh_|temp$|tmp$|tmpdir$|userprofile$|vscode_|xdg_|zdotdir$|__cf_user_text_encoding)/iv;
const SEED_BITS = 31;

// --- [TYPES] ---------------------------------------------------------------------------

const Channel = Schema.Literals(['containers', 'display', 'gpu', 'profile']);
const Sampling = Schema.Struct({ environment: Schema.optionalKey(Schema.NonEmptyString), flags: Schema.NonEmptyString.pipe(Schema.Array, Schema.optionalKey) });
const Toolchain = Schema.Struct({ variable: Schema.NonEmptyString, links: Schema.NonEmptyArray(Schema.NonEmptyString), copies: Schema.NonEmptyArray(Schema.NonEmptyString) });
const Policy = Schema.Struct({ sampling: Schema.optionalKey(Sampling), toolchain: Schema.optionalKey(Toolchain), fresh: Schema.optionalKey(Schema.Literal(true)) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePolicy = Schema.decodeUnknownEffect(Policy);
const decodeChannels = Schema.decodeUnknownEffect(Schema.Array(Schema.Array(Channel)));
const decodeSeed = Schema.decodeUnknownEffect(Schema.Union([Schema.Int, Schema.FiniteFromString]).check(Schema.isInt(), Schema.isBetween({ minimum: 0, maximum: 2 ** SEED_BITS - 1 })));
const decodeHash = Schema.decodeUnknownEffect(Schema.BigIntFromString);

const taskSeed = Effect.fnUntraced(function* (id: string, context: ExecutorContext) {
    const graph = yield* Effect.fromNullishOr(context.taskGraph);
    const task = yield* Effect.fromOption(Record.get(graph.tasks, id), () => new Cause.NoSuchElementError(`Missing Nx task ${id}`));
    const hash = task.hash ?? (context.projectName === task.target.project && context.targetName === task.target.target && context.configurationName === task.target.configuration ? process.env['NX_TASK_HASH'] : undefined);
    const digest = yield* Effect.fromOption(Option.fromUndefinedOr(hash).pipe(Option.filter(String.isNonEmpty)), () => new Cause.NoSuchElementError(`Missing Nx hash for ${id}`));
    return Number(BigInt.asUintN(SEED_BITS, yield* decodeHash(hashArray([digest]))));
});

const spawner = Effect.fnUntraced(function* (channels: readonly (typeof Channel.Type)[], seeded: Record.ReadonlyRecord<string, string>, toolchain: typeof Toolchain.Type | undefined) {
    const [fs, inherited] = yield* Effect.all([FileSystem.FileSystem, ChildProcessSpawner.ChildProcessSpawner]);
    const tmp = yield* fs.makeTempDirectoryScoped();
    const home = join(tmp, 'home');
    yield* Effect.forEach(platform === 'darwin' ? ['Library/Application Support', 'Documents', 'Downloads'] : ['.'], (folder) => fs.makeDirectory(join(home, folder), { recursive: true }), { concurrency: 'unbounded', discard: true });
    yield* UndefinedOr.match(toolchain, {
        onUndefined: () => Effect.void,
        onDefined: ({ variable, links, copies }) => {
            const source = process.env[variable] ?? homedir();
            const place = (patterns: typeof links, write: typeof fs.symlink) =>
                Effect.flatMap(
                    fs.glob(patterns, { root: source }),
                    Effect.forEach((at) => fs.makeDirectory(dirname(join(home, at)), { recursive: true }).pipe(Effect.andThen(write(join(source, at), join(home, at)))), { concurrency: 'unbounded', discard: true }),
                );
            return Effect.all([place(links, fs.symlink), place(copies, fs.copyFile)], { concurrency: 'unbounded', discard: true });
        },
    });
    const excluded = Record.collect(CHANNELS, (channel, pattern) => (channels.includes(channel) ? [] : [pattern])).flat();
    const allowed = (name: string) => !PRIVATE.test(name) && !excluded.some((pattern) => pattern.test(name));
    const owner = platform === 'darwin' && channels.includes('profile') ? userInfo().homedir : undefined;
    const docker = channels.includes('containers')
        ? Option.liftPredicate(process.env['DOCKER_CONFIG'] ?? '', String.hasNonWhitespace).pipe(
              Option.map((at) => resolve(at === '~' || at.startsWith('~/') || at.startsWith(`~${sep}`) ? join(homedir(), at.slice(2)) : at)),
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
    const ambient = Record.filter(process.env, (_, name) => allowed(name));
    const own = (command: ChildProcess.Command): ChildProcess.Command =>
        ChildProcess.isPipedCommand(command)
            ? own(command.left).pipe(ChildProcess.pipeTo(own(command.right), command.options))
            : ChildProcess.make(command.command, command.args, {
                  ...Struct.omit(command.options, ['env', 'extendEnv']),
                  env: { ...((command.options.extendEnv === true || command.options.env === undefined) && ambient), ...environment, ...Record.filter(command.options.env ?? {}, (value, name) => (allowed(name) && !Object.hasOwn(environment, name)) || value !== process.env[name]), ...seeded },
              });
    return ChildProcessSpawner.make((command) => inherited.spawn(own(command)));
});

const Launch = {
    Channel,
    Sampling,
    Toolchain,
    prepare: Effect.fnUntraced(function* ({ id, target, project, context, words, seed: override }: { readonly id: string; readonly target: string; readonly project: ProjectGraphProjectNode; readonly context: ExecutorContext; readonly words: readonly string[]; readonly seed: unknown }) {
        const declared = project.data.targets?.[target];
        const policy = yield* decodePolicy(declared?.metadata?.['launch']);
        const host: unknown = project.data.metadata?.['host'];
        const defaults = context.nxJsonConfiguration.pluginsConfig?.[NxWorkspace.library.name]?.['hostChannels'];
        const variant = context.taskGraph?.tasks[id]?.target.configuration ?? context.configurationName;
        const configuration: unknown = variant === undefined ? undefined : declared?.configurations?.[variant];
        const inherited = Predicate.isString(host) && Predicate.hasProperty(defaults, host) ? defaults[host] : undefined;
        const groups = [project.data.metadata, declared?.options, configuration, { channels: inherited }].flatMap((settings: unknown) => (Predicate.hasProperty(settings, 'channels') && settings.channels !== undefined ? [settings.channels] : []));
        const channels = Array.dedupe((yield* decodeChannels(groups)).flat());
        return yield* UndefinedOr.match(policy.sampling, {
            onUndefined: () => Effect.map(spawner(channels, {}, policy.toolchain), (made) => ({ spawner: made, seed: undefined, channels, words })),
            onDefined: Effect.fnUntraced(function* ({ flags = [], environment }) {
                const { seedArg, forwarded } = Array.match(words, {
                    onEmpty: () => ({ seedArg: undefined, forwarded: words }),
                    onNonEmpty: (args) => {
                        const { tokens, values } = parseArgs({ args: [...args], options: { seed: { type: 'string' } }, strict: false, tokens: true });
                        const stated = new Set(tokens.flatMap((token) => (token.kind === 'option' && token.name === 'seed' ? Array.range(token.index, token.index + Number(token.inlineValue === false)) : [])));
                        return { seedArg: values.seed, forwarded: args.filter((_, index) => !stated.has(index)) };
                    },
                });
                const seed = yield* policy.fresh === true
                    ? SecureRandom.SecureRandom.use((random) => random.intBetween(0, 2 ** SEED_BITS, { halfOpen: true })).pipe(Effect.tap((value) => Console.log(`${id} seed ${value}`)))
                    : UndefinedOr.match(override ?? seedArg, { onUndefined: () => taskSeed(id, context), onDefined: decodeSeed });
                const seeded = UndefinedOr.match(environment, { onUndefined: Record.empty<string, string>, onDefined: (name) => ({ [name]: `${seed}` }) });
                return { spawner: yield* spawner(channels, seeded, policy.toolchain), seed, channels, words: [...flags.map((flag) => `${flag}=${seed}`), ...forwarded] };
            }),
        });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Launch };
