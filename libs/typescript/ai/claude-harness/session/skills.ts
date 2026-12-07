import type { Args, EventResult, Frozen } from 'claude-code';
import { Array, Context, Data, Effect, Exit, FileSystem, Formatter, Glob, HashMap, HashSet, Layer, Option, Path, Predicate, Record, Ref, Result, Schema, SchemaGetter, SchemaIssue } from 'effect';
import { Yaml } from 'effect/encoding';
import { KeyValueStore } from 'effect/persistence';
import type { Mod } from '#/mod';

// --- [TYPES] ---------------------------------------------------------------------------

type State = { readonly loaded: HashMap.HashMap<Option.Option<string>, HashSet.HashSet<string>>; readonly skills: Record.ReadonlyRecord<string, Skill> };
type Found = { readonly file: string; readonly name: (read: Frontmatter) => string };
type Internal = { readonly state: Ref.Ref<State>; readonly agents: Ref.Ref<Record.ReadonlyRecord<string, readonly string[]>> };

// --- [CONSTANTS] -----------------------------------------------------------------------

const INTERNAL = Symbol.for('@rasm/claude-harness/session/skills/internal');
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
            return yaml === undefined ? Effect.succeed({}) : Effect.fromResult(Yaml.parse(yaml)).pipe(Effect.mapBoth({ onSuccess: (parsed) => parsed ?? {}, onFailure: (cause) => new SchemaIssue.InvalidValue({ message: `frontmatter: invalid YAML, ${Formatter.format(cause)}` }, text, options) }));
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
const SkillResult = Schema.Struct({ success: Schema.Literal(true), commandName: Schema.String, agentId: Schema.String.pipe(Schema.optional) });

// --- [SERVICES] ------------------------------------------------------------------------

class Skills extends Context.Service<
    Skills,
    {
        readonly state: Effect.Effect<State>;
        readonly text: (skill: string) => Effect.Effect<Option.Option<string>, KeyValueStore.KeyValueStoreError>;
        readonly [INTERNAL]: Internal;
    }
>()('@rasm/claude-harness/session/skills') {
    static readonly mod: Mod<Skills> = {
        layer: Layer.effect(
            Skills,
            Effect.gen(function* () {
                const [store, stateRef, agentsRef] = yield* Effect.all([KeyValueStore.KeyValueStore, Ref.make<State>({ loaded: HashMap.empty(), skills: {} }), Ref.make<Record.ReadonlyRecord<string, readonly string[]>>({})]);
                const texts = KeyValueStore.prefix(store, TEXT_PREFIX);
                return { state: Ref.get(stateRef), text: (name: string) => Effect.map(texts.get(name), Option.fromUndefinedOr), [INTERNAL]: { state: stateRef, agents: agentsRef } };
            }),
        ),
        hooks: {
            'session.end': (e, next) =>
                Effect.ensuring(
                    next(e),
                    Skills.use((skills) => Ref.update(skills[INTERNAL].state, (held) => ({ ...held, loaded: HashMap.empty() }))),
                ),
            'plugin.register': (e, next) => Effect.tap(next(e), ({ refuse }) => (refuse === undefined ? readPlugin(e) : Effect.void)),
            'turn.start': (e, next) => Effect.andThen(recordTurnCommands(e), next(e)),
            'agent.register': (e, next) => Effect.tap(next(e), ({ value }) => (value === undefined ? Effect.void : Skills.use((skills) => Ref.update(skills[INTERNAL].agents, Record.set(value.agent, e.skills ?? []))))),
            'agent.spawn': (e, next) => Effect.tap(next(e), ({ agentId }) => (agentId === undefined ? Effect.void : recordSpawn(e, agentId))),
            'tool.call': (e, next) => Effect.tap(next(e), (answer) => (e.tool === 'Skill' ? recordSkillCall(e, answer) : Effect.void)),
            'skill.prompt': (e, next) => Effect.tap(next(e), ({ text }) => recordSkillPrompt(e, text)),
        },
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const recordLoaded = (agent: Option.Option<string>, names: readonly string[]) =>
    Array.isReadonlyArrayNonEmpty(names)
        ? Skills.use((skills) =>
              Ref.update(skills[INTERNAL].state, (held) => ({
                  ...held,
                  loaded: HashMap.set(held.loaded, agent, held.loaded.pipe(HashMap.get(agent), Option.getOrElse(HashSet.empty<string>), HashSet.union(HashSet.fromIterable(names)))),
              })),
          )
        : Effect.void;
const recordTurnCommands = (e: Frozen<Args<'turn.start'>>) =>
    recordLoaded(
        Option.fromUndefinedOr(e.agentId),
        e.text
            .matchAll(COMMAND_NAME)
            .flatMap(({ groups }) => Option.toArray(Option.fromUndefinedOr(groups?.['name'])))
            .toArray(),
    );
const recordSpawn = Effect.fnUntraced(function* (e: Frozen<Args<'agent.spawn'>>, agentId: string) {
    const { state: stateRef, agents: agentsRef } = (yield* Skills)[INTERNAL];
    yield* e.fork
        ? Ref.update(stateRef, (held) => {
              const inherited = held.loaded.pipe(HashMap.get(Option.fromUndefinedOr(e.parentAgentId)), Option.getOrElse(HashSet.empty<string>));
              const child = Option.some(agentId);
              return HashSet.size(inherited) === 0 ? held : { ...held, loaded: HashMap.set(held.loaded, child, held.loaded.pipe(HashMap.get(child), Option.getOrElse(HashSet.empty<string>), HashSet.union(inherited))) };
          })
        : agentsRef.pipe(
              Ref.get,
              Effect.flatMap((types) => recordLoaded(Option.some(agentId), types[e.subagentType] ?? [])),
          );
});
const recordSkillCall = (e: Frozen<Args<'tool.call'>>, answer: EventResult<'tool.call'>) =>
    answer.deny !== undefined || answer.isError === true
        ? Effect.void
        : Option.match(Schema.decodeUnknownOption(SkillResult)(answer.result), {
              onNone: () => Effect.void,
              onSome: ({ agentId, commandName }) => recordLoaded(Option.fromUndefinedOr(agentId ?? e.agentId), [commandName]),
          });
const recordSkillPrompt = Effect.fnUntraced(function* (e: Frozen<Args<'skill.prompt'>>, text: string) {
    const [store, skills] = yield* Effect.all([KeyValueStore.KeyValueStore, Skills]);
    const recordText = KeyValueStore.prefix(store, TEXT_PREFIX)
        .set(e.skill, text)
        .pipe(Effect.catchCause((cause) => Effect.logWarning('skill text unrecorded', cause).pipe(Effect.annotateLogs({ skill: e.skill }))));
    const [metaExit] = yield* Effect.all([Effect.exit(Schema.decodeEffect(Frontmatter)(e.frontmatter)), recordText], { concurrency: 'unbounded' });
    yield* Exit.match(metaExit, {
        onFailure: (cause) => Effect.logWarning('skill frontmatter unrecorded', cause).pipe(Effect.annotateLogs({ skill: e.skill })),
        onSuccess: (frontmatter) => Ref.update(skills[INTERNAL].state, (held) => ({ ...held, skills: Record.set(held.skills, e.skill, Skill.of(Option.fromUndefinedOr(e.path), frontmatter)) })),
    });
});
const decodeDefinitions = (fs: FileSystem.FileSystem, e: Frozen<Args<'plugin.register'>>, kind: 'skills' | 'agents', found: readonly Found[]) => {
    const provided = HashSet.fromIterable(e.provides[kind]);
    const includeAll = e.unread.includes(kind);
    return Effect.filterMapEffect(
        found,
        ({ file, name }) =>
            fs.readFileString(file).pipe(
                Effect.flatMap(Schema.decodeEffect(Definition)),
                Effect.map((read) => Result.succeed([name(read), file, read] as const)),
                Effect.catchCause((cause) => Effect.as(Effect.logWarning('frontmatter unread', cause).pipe(Effect.annotateLogs({ plugin: e.name, file })), Result.failVoid)),
            ),
        { concurrency: 'unbounded' },
    ).pipe(Effect.map(Array.filter(([named]) => includeAll || HashSet.has(provided, named))));
};
const resolveName = (declared: string | null | undefined, fallback: string) => (declared !== undefined && declared !== null && declared !== '' ? declared : fallback);
const skillName =
    (plugin: string, fallback: string) =>
    ({ name }: Frontmatter) => {
        const resolved = resolveName(name, fallback);
        return resolved.startsWith(`${plugin}:`) ? resolved : `${plugin}:${resolved}`;
    };
const collectAgentEntries = (path: Path.Path, e: Frozen<Args<'plugin.register'>>, agentsDir: string, nested: readonly string[], files: string | readonly string[] | undefined): readonly Found[] => [
    ...nested.map((file): Found => ({ file: path.join(agentsDir, file), name: ({ name }) => [e.name, ...file.split('/').slice(0, -1), resolveName(name, path.basename(file, '.md'))].join(':') })),
    ...Array.ensure(files ?? []).map((file): Found => ({ file: path.resolve(e.root, file), name: ({ name }) => `${e.name}:${resolveName(name, path.basename(file, '.md'))}` })),
];
const collectSkillEntries = (path: Path.Path, plugin: string, globbed: readonly (readonly [string, readonly string[]])[]): readonly Found[] =>
    globbed.flatMap(([folder, found]): readonly Found[] => found.map((file): Found => ({ file: path.join(folder, file), name: skillName(plugin, file === 'SKILL.md' ? path.basename(folder) : path.dirname(file)) })));
const globSkillFolder =
    (fs: FileSystem.FileSystem) =>
    ([folder, pattern]: readonly [string, string]) =>
        Effect.map(fs.glob(pattern, { root: folder }), (found) => [folder, found] as const);
const readPlugin = Effect.fnUntraced(
    function* (e: Frozen<Args<'plugin.register'>>) {
        const [fs, path, skillsService] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Skills]);
        yield* path.isAbsolute(e.root)
            ? Effect.gen(function* () {
                  const { skills: folders = [], agents: files } = yield* fs.readFileString(path.join(e.root, '.claude-plugin', 'plugin.json')).pipe(
                      Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')),
                      Effect.flatMap(Schema.decodeEffect(Manifest)),
                  );
                  const agentsDir = path.join(e.root, 'agents');
                  const resolvedFolders = Array.dedupe(['skills', ...Array.ensure(folders)].map((folder) => path.resolve(e.root, folder)));
                  const skillGlobs: readonly (readonly [string, string])[] = [...(resolvedFolders.includes(e.root) ? [] : ([[e.root, 'SKILL.md']] as const)), ...resolvedFolders.map((folder) => [folder, '{SKILL.md,*/SKILL.md}'] as const)];
                  const [globbed, nested] = yield* Effect.all([Effect.forEach(skillGlobs, globSkillFolder(fs), { concurrency: 'unbounded' }), files === undefined ? fs.glob('**/*.md', { root: agentsDir }) : Effect.succeed([])], { concurrency: 'unbounded' });
                  const [skills, types] = yield* Effect.all([decodeDefinitions(fs, e, 'skills', collectSkillEntries(path, e.name, globbed)), decodeDefinitions(fs, e, 'agents', collectAgentEntries(path, e, agentsDir, nested, files))], { concurrency: 'unbounded' });
                  const registeredSkills = Record.fromEntries(skills.map(([name, at, read]) => [name, Skill.of(Option.some(at), read)]));
                  const registeredAgents = Record.fromEntries(types.map(([name, , { skills: preloaded }]) => [name, preloaded ?? []]));
                  yield* Ref.update(skillsService[INTERNAL].state, (held) => ({ ...held, skills: { ...held.skills, ...registeredSkills } }));
                  yield* Ref.update(skillsService[INTERNAL].agents, (held) => ({ ...held, ...registeredAgents }));
              })
            : Effect.void;
    },
    (effect, e) => Effect.catchCause(effect, (cause) => Effect.logWarning('skills unread', cause).pipe(Effect.annotateLogs({ plugin: e.name, root: e.root }))),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Skills };
