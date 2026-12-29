import { runProcess } from '@rasm/process/run';
import { Array, Effect, Equal, FileSystem, flow, Option, Order, Record, Schema, String, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { CommandLine } from 'effect/process';
import { ShellError } from '#/errors';
import { Usage } from '#/programs/usage';

// --- [TYPES] ---------------------------------------------------------------------------

const Names = Schema.Struct(Struct.Record(['Longhand', 'Shorthand'], Schema.optionalKey(Schema.String)));
class Command extends Schema.Class<Command, { readonly brand: unique symbol }>('Command')({ Name: Schema.String, LocalFlags: Schema.optionalKey(Schema.Array(Names)), Commands: Schema.optionalKey(Schema.Array(Schema.suspend((): Schema.Codec<Command, unknown> => Command))) }) {
    spellings(names: Array.NonEmptyArray<string>) {
        const [short, alias] = names;
        const long = alias === short ? this.LocalFlags?.find(({ Shorthand }) => Shorthand === short.slice(1))?.Longhand : undefined;
        return long === undefined ? names : Array.make(short, `-${long}`);
    }
}

const SpecFlags = Schema.Record(Schema.String, Schema.Union([Schema.String, Schema.Null, Schema.Struct({ nargs: Schema.optionalKey(Schema.Int) })]))
    .check(Schema.makeFilter((flags) => Record.keys(flags).every((key) => /^-\S+(?:, -\S+)?$/v.test(key)) || 'a flag spelling'))
    .pipe(Schema.NullOr, Schema.optionalKey);
class Spec extends Schema.Class<Spec, { readonly brand: unique symbol }>('Spec')({
    name: Schema.String,
    aliases: Schema.String.pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
    ...Struct.Record(['flags', 'persistentflags'], SpecFlags),
    parsing: Schema.optionalKey(Schema.Literals(['interspersed', 'non-interspersed', 'disabled'])),
    commands: Schema.suspend((): Schema.Codec<Spec, unknown> => Spec).pipe(Schema.Array, Schema.NullOr, Schema.optionalKey),
}) {
    get program() {
        return String.split(this.name, ' ')[0];
    }

    usage(command?: Command): Usage {
        const flag = (key: string, value: NonNullable<typeof SpecFlags.Type>[string]): Usage['flags'][number] => {
            const modifiers = /(?<![!&*=?])[!&*=?]+$/v.exec(key.slice(2))?.[0] ?? '';
            const names = String.split(key.slice(0, key.length - modifiers.length), ', ');
            const nargs = typeof value === 'object' ? value?.nargs : undefined;
            const count = nargs === undefined || nargs === 0 ? 1 : nargs;
            const required = modifiers.includes('=') ? count : 0;
            return { spellings: command?.spellings(names) ?? names, arity: modifiers.includes('?') ? 'delimited' : required };
        };
        const commands = Map.groupBy(command?.Commands ?? [], Struct.get('Name'));
        return Usage.from({
            name: this.program,
            aliases: this.aliases ?? [],
            flags: Record.collect(this.flags ?? {}, flag),
            inherited: Record.collect(this.persistentflags ?? {}, flag),
            interspersed: Option.map(Option.fromUndefinedOr(this.parsing), (mode) => (mode === 'non-interspersed' ? 0 : mode)),
            commands: this.commands?.map((child) => child.usage(commands.get(child.program)?.[0])) ?? [],
        });
    }
}

const Completer = Schema.Struct({ group: Schema.String, ...Struct.Record(['overlay', 'spec'], Schema.optionalKey(Schema.String)) });

class Carapace extends Schema.Class<Carapace, { readonly brand: unique symbol }>('Carapace')({ version: Schema.String, completers: Schema.Record(Schema.String, Schema.Array(Completer)) }) {
    readonly groups: readonly string[] = Array.sort(new Set(Record.values(this.completers).flatMap((variants) => variants.filter(({ spec }) => spec === undefined).map(Struct.get('group')))), Order.String);

    // --- [DISCOVERY]

    static readonly #run = (args: readonly string[], env: Record.ReadonlyRecord<string, string> = {}) => Effect.map(runProcess(['carapace', ...args], { env: { CARAPACE_BRIDGES: '', ...env } }), Struct.get('stdout'));

    static readonly installed = Effect.all({ version: Effect.map(Carapace.#run(['--version']), (version) => version.trim()), completers: Effect.flatMap(Carapace.#run(['--list']), Schema.decodeEffect(Schema.fromJsonString(Carapace.fields.completers))) }, { concurrency: 'unbounded' }).pipe(
        Effect.map((release) => new Carapace(release)),
        Effect.asSome,
        Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, CommandLine.display(['carapace', '--version', '--list']))),
    );

    // --- [DESCRIPTIONS]

    static readonly read = (path: string) => FileSystem.FileSystem.use((fs) => Effect.flatMap(fs.readFileString(path), (text) => decodeSpec(text, fs.readFileString(`${path}.json`)))).pipe(Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, path)));

    static readonly #spec = (program: string) => {
        const read = (format: string) => Carapace.#run([program, format], { XDG_CONFIG_HOME: '/' });
        return read('spec').pipe(
            Effect.flatMap((text) => (String.hasNonWhitespace(text) ? Effect.asSome(decodeSpec(text, read('export'))) : Effect.succeedNone)),
            Effect.mapError(ShellError.from({ _tag: 'Unavailable' }, CommandLine.display(['carapace', program, 'spec']))),
        );
    };

    describe(program: string, catalog: Pick<Carapace, 'version' | 'groups'>) {
        const variants = Option.getOrElse(Record.get(this.completers, program), () => []);
        const groups = variants.filter(({ group, spec }) => group !== 'bridge' && spec === undefined);
        const bundled = this.version === catalog.version && Equal.equals(this.groups, catalog.groups);
        const paths = new Set(variants.flatMap(({ overlay, spec }) => [...Array.fromNullishOr(spec), ...Array.fromNullishOr(overlay)]));
        const specs = Effect.forEach(paths, Carapace.read);
        const unix = groups.slice(1).some(({ group }) => group === 'unix') ? Carapace.#spec(`${program}@unix`) : Effect.succeedNone;
        const host = bundled || groups.length === 0 ? Effect.succeedNone : Effect.all([Carapace.#spec(program), unix], { concurrency: 'unbounded' }).pipe(Effect.map(([primary, shared]) => Option.map(primary, (usage) => Carapace.supplement(usage, shared))));
        return Effect.all({ host, specs });
    }

    static readonly supplement = (usage: Usage, unix: Option.Option<Usage>) =>
        Option.match(unix, {
            onNone: () => usage,
            onSome: ({ flags }) => {
                const additions = flags.flatMap(({ spellings, arity }) => {
                    const visible = spellings.filter((spelling) => !Option.exists(usage.flag(spelling), (host) => host.arity !== arity || host.spellings.some((name) => !spellings.includes(name))));
                    return Array.isArrayNonEmpty(visible) ? [{ spellings: visible, arity }] : [];
                });
                return additions.length === 0 ? usage : Usage.from({ ...usage, flags: [...additions, ...usage.flags] });
            },
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parse = flow(Yaml.parse, Effect.fromResult, Effect.flatMap(Schema.decodeUnknownEffect(Spec)));
const decodeCommand = Schema.decodeEffect(Schema.fromJsonString(Command));
const decodeSpec = Effect.fnUntraced(function* <E, R>(text: string, names: Effect.Effect<string, E, R>) {
    const spec = yield* parse(text);
    return spec.usage(/^ +(?<short>-[^\n ,]+), \k<short>[!&*=?]*:/mv.test(text) ? yield* Effect.flatMap(names, decodeCommand) : undefined);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Carapace };
