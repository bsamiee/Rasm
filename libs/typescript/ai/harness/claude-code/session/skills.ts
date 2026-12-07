import type { Args, EventResult, Frozen } from 'claude-code';
import { Array, Context, Data, Effect, Exit, FileSystem, Formatter, Glob, HashMap, HashSet, Layer, Option, Path, Predicate, Record, Ref, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { Yaml } from 'effect/encoding';
import { KeyValueStore } from 'effect/persistence';
import type { Mod } from '#/mod';

// --- [TYPES] ---------------------------------------------------------------------------

interface State {
    readonly loaded: HashMap.HashMap<Option.Option<string>, HashSet.HashSet<string>>;
    readonly skills: Record.ReadonlyRecord<string, Skill>;
}
interface Found {
    readonly file: string;
    readonly name: (read: Frontmatter) => string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const COMMAND_NAME = /^<command-name>\/(?<name>[^<\s]+)<\/command-name>$/gmu;
const FRONTMATTER = /^---\r?\n(?:---(?:\r?\n|$)|(?<yaml>[^]*?)\r?\n---(?:\r?\n|$))/u;
const PATTERN_SEPARATOR = /\s*,\s*(?![^{]*\})/u;
const TEXT_PREFIX = 'skill:';

// --- [MODELS] --------------------------------------------------------------------------

const Paths = Schema.Union([Schema.String, Schema.String.pipe(Schema.Array)]);
const Manifest = Schema.fromJsonString(Schema.Struct({ skills: Paths.pipe(Schema.optional), agents: Paths.pipe(Schema.optional) }));
class Frontmatter extends Schema.Opaque<Frontmatter>()(
    Schema.Struct({
        name: Schema.String.pipe(Schema.NullOr, Schema.optional),
        paths: Paths.pipe(Schema.NullOr, Schema.optional),
        skills: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.optional),
    }),
) {}
const Definition = Schema.String.pipe(
    Schema.decodeTo(Schema.Unknown, {
        decode: SchemaGetter.transformEffect((text: string, options) => {
            const yaml = FRONTMATTER.exec(text)?.groups?.['yaml'];
            if (yaml === undefined) {
                return Effect.succeed({});
            }
            return Effect.fromResult(Yaml.parse(yaml)).pipe(
                Effect.mapBoth({
                    onSuccess: (parsed) => parsed ?? {},
                    onFailure: (cause) => new SchemaIssue.InvalidValue({ message: `frontmatter: invalid YAML, ${Formatter.format(cause)}` }, text, options),
                }),
            );
        }),
        encode: SchemaGetter.forbiddenEncoding,
    }),
    Schema.decodeTo(Frontmatter),
);
class Skill extends Data.Class<{ readonly path: Option.Option<string>; readonly paths: readonly Glob.Glob[] }> {
    static readonly of = (path: Option.Option<string>, { paths }: Frontmatter) => {
        const raw = paths ?? [];
        const patterns = (Predicate.isString(raw) ? raw.split(PATTERN_SEPARATOR) : raw)
            .map((pattern) => pattern.trim())
            .filter(Predicate.isTruthy)
            .map((pattern) => Glob.make(pattern));
        return new Skill({ path, paths: patterns });
    };
}
const SkillResult = Schema.Struct({
    success: Schema.Literal(true),
    commandName: Schema.String,
    agentId: Schema.String.pipe(Schema.optional),
});

// --- [SERVICES] ------------------------------------------------------------------------

const stateRef = Ref.makeUnsafe<State>({ loaded: HashMap.empty(), skills: {} });
const agentsRef = Ref.makeUnsafe<Record.ReadonlyRecord<string, readonly string[]>>({});

class Skills extends Context.Service<
    Skills,
    {
        readonly state: Effect.Effect<State>;
        readonly text: (skill: string) => Effect.Effect<Option.Option<string>, KeyValueStore.KeyValueStoreError>;
    }
>()('@rasm/claude-code/session/skills') {
    static readonly mod: Mod<Skills> = {
        layer: Layer.effect(
            Skills,
            KeyValueStore.KeyValueStore.useSync((store) => {
                const texts = KeyValueStore.prefix(store, TEXT_PREFIX);
                return {
                    state: Ref.get(stateRef),
                    text: (name: string) => Effect.map(texts.get(name), Option.fromUndefinedOr),
                };
            }),
        ),
        hooks: {
            'session.end': (e, next) =>
                Effect.ensuring(
                    next(e),
                    Ref.update(stateRef, (held) => ({ ...held, loaded: HashMap.empty() })),
                ),
            'plugin.register': (e, next) => Effect.tap(next(e), ({ refuse }) => (refuse === undefined ? readPlugin(e) : Effect.void)),
            'turn.start': (e, next) => Effect.andThen(recordTurnCommands(e), next(e)),
            'agent.register': (e, next) => Effect.tap(next(e), ({ value }) => (value === undefined ? Effect.void : Ref.update(agentsRef, Record.set(value.agent, e.skills ?? [])))),
            'agent.spawn': (e, next) => Effect.tap(next(e), ({ agentId }) => (agentId === undefined ? Effect.void : recordSpawn(e, agentId))),
            'tool.call': (e, next) => Effect.tap(next(e), (answer) => (e.tool === 'Skill' ? recordSkillCall(e, answer) : Effect.void)),
            'skill.prompt': (e, next) => Effect.tap(next(e), ({ text }) => recordSkillPrompt(e, text)),
        },
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const recordLoaded = (agent: Option.Option<string>, names: readonly string[]) => {
    if (!Array.isReadonlyArrayNonEmpty(names)) {
        return Effect.void;
    }
    return Ref.update(stateRef, (held) => ({
        ...held,
        loaded: HashMap.set(held.loaded, agent, held.loaded.pipe(HashMap.get(agent), Option.getOrElse(HashSet.empty<string>), HashSet.union(HashSet.fromIterable(names)))),
    }));
};
const recordTurnCommands = (e: Frozen<Args<'turn.start'>>) => {
    const names = e.text
        .matchAll(COMMAND_NAME)
        .flatMap(({ groups }) => Option.toArray(Option.fromUndefinedOr(groups?.['name'])))
        .toArray();
    return recordLoaded(Option.fromUndefinedOr(e.agentId), names);
};
const recordSpawn = Effect.fnUntraced(function* (e: Frozen<Args<'agent.spawn'>>, agentId: string) {
    if (e.fork) {
        const parent = Option.fromUndefinedOr(e.parentAgentId);
        const child = Option.some(agentId);
        yield* Ref.update(stateRef, (held) => {
            const inherited = held.loaded.pipe(HashMap.get(parent), Option.getOrElse(HashSet.empty<string>));
            return HashSet.size(inherited) === 0 ? held : { ...held, loaded: HashMap.set(held.loaded, child, held.loaded.pipe(HashMap.get(child), Option.getOrElse(HashSet.empty<string>), HashSet.union(inherited))) };
        });
        return;
    }
    const types = yield* Ref.get(agentsRef);
    yield* recordLoaded(Option.some(agentId), types[e.subagentType] ?? []);
});
const recordSkillCall = (e: Frozen<Args<'tool.call'>>, answer: EventResult<'tool.call'>) => {
    if (answer.deny !== undefined || answer.isError === true) {
        return Effect.void;
    }
    const decoded = Schema.decodeUnknownOption(SkillResult)(answer.result);
    if (Option.isNone(decoded)) {
        return Effect.void;
    }
    const { agentId, commandName } = decoded.value;
    return recordLoaded(Option.fromUndefinedOr(agentId ?? e.agentId), [commandName]);
};
const recordSkillPrompt = Effect.fnUntraced(function* (e: Frozen<Args<'skill.prompt'>>, text: string) {
    const store = yield* KeyValueStore.KeyValueStore;
    const recordText = KeyValueStore.prefix(store, TEXT_PREFIX)
        .set(e.skill, text)
        .pipe(Effect.catchCause((cause) => Effect.logWarning('skill text unrecorded', cause).pipe(Effect.annotateLogs({ skill: e.skill }))));
    const [metaExit] = yield* Effect.all([Effect.exit(Schema.decodeEffect(Frontmatter)(e.frontmatter)), recordText], { concurrency: 'unbounded' });
    if (Exit.isFailure(metaExit)) {
        yield* Effect.logWarning('skill frontmatter unrecorded', metaExit.cause).pipe(Effect.annotateLogs({ skill: e.skill }));
        return;
    }
    yield* Ref.update(stateRef, (held) => ({ ...held, skills: Record.set(held.skills, e.skill, Skill.of(Option.fromUndefinedOr(e.path), metaExit.value)) }));
});
const readOneDefinition = (fs: FileSystem.FileSystem, plugin: string, { file, name }: Found) =>
    fs.readFileString(file).pipe(
        Effect.flatMap(Schema.decodeEffect(Definition)),
        Effect.map((read) => Result.succeed([name(read), file, read] as const)),
        Effect.catchCause((cause) => Effect.as(Effect.logWarning('frontmatter unread', cause).pipe(Effect.annotateLogs({ plugin, file })), Result.failVoid)),
    );
const decodeDefinitions = (fs: FileSystem.FileSystem, e: Frozen<Args<'plugin.register'>>, kind: 'skills' | 'agents', found: readonly Found[]) => {
    const provided = HashSet.fromIterable(e.provides[kind]);
    const includeAll = e.unread.includes(kind);
    return Effect.filterMapEffect(found, (entry) => readOneDefinition(fs, e.name, entry), { concurrency: 'unbounded' }).pipe(Effect.map(Array.filter(([named]) => includeAll || HashSet.has(provided, named))));
};
const resolveName = (declared: string | null | undefined, fallback: string) => (declared !== undefined && declared !== null && declared !== '' ? declared : fallback);
const skillName =
    (plugin: string, fallback: string) =>
    ({ name }: Frontmatter) => {
        const resolved = resolveName(name, fallback);
        return resolved.startsWith(`${plugin}:`) ? resolved : `${plugin}:${resolved}`;
    };
const collectSkillEntries = (path: Path.Path, plugin: string, globbed: readonly (readonly [string, readonly string[]])[]): readonly Found[] =>
    globbed.flatMap(([folder, found]): readonly Found[] =>
        found.map((file): Found => ({
            file: path.join(folder, file),
            name: skillName(plugin, file === 'SKILL.md' ? path.basename(folder) : path.dirname(file)),
        })),
    );
const collectAgentEntries = (path: Path.Path, e: Frozen<Args<'plugin.register'>>, agentsDir: string, nested: readonly string[], files: typeof Paths.Type | undefined): readonly Found[] => [
    ...nested.map((file): Found => ({ file: path.join(agentsDir, file), name: ({ name }) => [e.name, ...file.split('/').slice(0, -1), resolveName(name, path.basename(file, '.md'))].join(':') })),
    ...Array.ensure(files ?? []).map((file): Found => ({ file: path.resolve(e.root, file), name: ({ name }) => `${e.name}:${resolveName(name, path.basename(file, '.md'))}` })),
];
const globSkillFolder =
    (fs: FileSystem.FileSystem) =>
    ([folder, pattern]: readonly [string, string]) =>
        Effect.map(fs.glob(pattern, { root: folder }), (found) => [folder, found] as const);
const readPlugin = Effect.fnUntraced(
    function* (e: Frozen<Args<'plugin.register'>>) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        if (!path.isAbsolute(e.root)) {
            return;
        }
        const { skills: folders = [], agents: files } = yield* fs.readFileString(path.join(e.root, '.claude-plugin', 'plugin.json')).pipe(
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
            Effect.flatMap(Schema.decodeEffect(Manifest)),
        );
        const agentsDir = path.join(e.root, 'agents');
        const resolvedFolders = Array.dedupe(['skills', ...Array.ensure(folders)].map((folder) => path.resolve(e.root, folder)));
        const rootGlob: readonly (readonly [string, string])[] = resolvedFolders.includes(e.root) ? [] : [[e.root, 'SKILL.md']];
        const skillGlobs: readonly (readonly [string, string])[] = [...rootGlob, ...resolvedFolders.map((folder) => [folder, '{SKILL.md,*/SKILL.md}'] as const)];
        const [globbed, nested] = yield* Effect.all([Effect.forEach(skillGlobs, globSkillFolder(fs), { concurrency: 'unbounded' }), files === undefined ? fs.glob('**/*.md', { root: agentsDir }) : Effect.succeed([])], { concurrency: 'unbounded' });
        const [skills, types] = yield* Effect.all([decodeDefinitions(fs, e, 'skills', collectSkillEntries(path, e.name, globbed)), decodeDefinitions(fs, e, 'agents', collectAgentEntries(path, e, agentsDir, nested, files))], { concurrency: 'unbounded' });
        const registeredSkills = Record.fromEntries(skills.map(([name, at, read]) => [name, Skill.of(Option.some(at), read)]));
        const registeredAgents = Record.fromEntries(types.map(([name, , { skills: preloaded }]) => [name, preloaded ?? []]));
        yield* Ref.update(stateRef, (held) => ({ ...held, skills: { ...held.skills, ...registeredSkills } }));
        yield* Ref.update(agentsRef, (held) => ({ ...held, ...registeredAgents }));
    },
    (effect, e) => Effect.catchCause(effect, (cause) => Effect.logWarning('skills unread', cause).pipe(Effect.annotateLogs({ plugin: e.name, root: e.root }))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Skills };
