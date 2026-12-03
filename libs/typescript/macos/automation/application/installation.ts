import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Equivalence, Function, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { ApplicationFailure } from '#/failure';

// --- [MODELS] --------------------------------------------------------------------------

class ScriptingTerm extends Schema.Opaque<ScriptingTerm>()(Schema.Struct({ name: Schema.String, code: Schema.String })) {}
class ScriptingCommand extends Schema.Opaque<ScriptingCommand>()(ScriptingTerm.mapFields(Struct.assign({ parameters: Schema.Array(ScriptingTerm.mapFields(Struct.assign({ types: Schema.Array(Schema.String), list: Schema.Boolean, enumerators: Schema.Array(ScriptingTerm) }))) }))) {}
const Kind = Schema.Literals(['suite', 'command', 'class', 'record-type', 'value-type', 'enumeration']);
class ScriptingDictionary extends Schema.Opaque<ScriptingDictionary>()(Schema.Struct({ ...Struct.Record(Kind.literals, Schema.Array(ScriptingTerm)), command: Schema.Array(ScriptingCommand), script: Schema.OptionFromOptionalKey(ScriptingCommand), open: Schema.OptionFromOptionalKey(ScriptingCommand) })) {
    static readonly Kind = Kind;
}
class Installation extends Schema.Class<Installation, { readonly brand: unique symbol }>('Installation')({
    url: Schema.URL,
    executable: Schema.OptionFromOptionalKey(Schema.URL),
    identifier: Schema.String,
    name: Schema.String,
    bundleName: Schema.OptionFromOptionalKey(Schema.String),
    version: Schema.OptionFromOptionalKey(Schema.String),
    build: Schema.OptionFromOptionalKey(Schema.String),
    scriptable: Schema.OptionFromOptionalKey(Schema.Boolean),
    activationPolicy: Schema.Union([Schema.Literals(['regular', 'accessory', 'prohibited']), Schema.TemplateLiteral([Schema.Int])]),
    documentTypes: Schema.Struct({ role: Schema.optionalKey(Schema.String), extensions: Schema.Array(Schema.String) }).pipe(Schema.Array, Schema.OptionFromOptionalKey),
    urlSchemes: Schema.String.pipe(Schema.Array, Schema.OptionFromOptionalKey),
    multipleInstancesProhibited: Schema.OptionFromOptionalKey(Schema.Boolean),
    quarantine: Schema.OptionFromOptionalKey(Schema.Struct({ agentName: Schema.optionalKey(Schema.String), originURL: Schema.optionalKey(Schema.String) })),
    claim: Schema.OptionFromOptionalKey(Schema.Struct({ prefixes: Schema.Array(Schema.String), server: Schema.String, scope: Schema.String })),
    appIntents: Schema.Struct({
        identifier: Schema.String,
        title: Schema.optionalKey(Schema.String),
        openAppWhenRun: Schema.Boolean,
        parameters: Schema.Array(Schema.Struct({ name: Schema.String, isOptional: Schema.Boolean })),
    }).pipe(Schema.Array, Schema.OptionFromOptionalKey),
    unread: ApplicationFailure.Stated.pipe(Schema.Array, Schema.optionalKey),
}) {
    static readonly Dictionary = ScriptingDictionary;
    static get Listing(): typeof InstallationListing {
        return InstallationListing;
    }
}
class InstallationListing extends Schema.Opaque<InstallationListing>()(Schema.Struct({ installations: Schema.Array(Installation), unreadable: Schema.Array(ApplicationFailure.Stated) })) {}
class ApplicationEntry extends Schema.Class<ApplicationEntry, { readonly brand: unique symbol }>('ApplicationEntry')({
    ...Installation.fields,
    product: Schema.String,
    channel: Schema.OptionFromOptionalKey(Schema.Literals(['release', 'beta'])),
    drivenBy: Installation.fields.claim,
}) {
    static readonly Offer = Schema.Struct(Struct.omit(ApplicationEntry.fields, ['drivenBy']));
    static readonly names = (row: ApplicationEntry, query: string) => Array.containsWith(Unmatched.named)([row.name, row.identifier, row.url.href], query);
    static readonly byBundle = Function.memoize((rows: readonly ApplicationEntry[]) => Record.fromIterableBy(rows, (row) => row.url.href));
    static readonly instancesOf = (rows: readonly Instance[], holder: { readonly attaches: (instance: Instance) => boolean }) => (row: Pick<ApplicationEntry, 'url' | 'identifier'>) => {
        const [own, elsewhere] = Array.partition(Option.getOrElse(Record.get(byIdentifier(rows), row.identifier), Array.empty), (each) => (each.url.href === row.url.href ? Result.succeed(each) : Result.fail(each)));
        const [held, foreign] = Array.partition(elsewhere, (each) => (holder.attaches(each) ? Result.succeed(each) : Result.fail(each)));
        return { matched: Array.isReadonlyArrayNonEmpty(own) ? own : held, foreign };
    };
    static readonly lookup = Effect.fnUntraced(function* <E>(rows: readonly ApplicationEntry[], query: string, further: Effect.Effect<readonly ApplicationEntry[], E>) {
        const named = (held: readonly ApplicationEntry[]) => held.filter((row) => ApplicationEntry.names(row, query) || Array.containsWith(Unmatched.named)([row.product, ...Option.toArray(row.bundleName)], query));
        const listed = named(rows);
        const more = Array.isReadonlyArrayEmpty(listed) ? yield* further : [];
        const all = [...rows, ...more];
        const matched = Option.liftPredicate(listed, Array.isReadonlyArrayNonEmpty).pipe(
            Option.orElse(() => Option.liftPredicate(named(more), Array.isReadonlyArrayNonEmpty)),
            Option.orElse(() => Option.liftPredicate(Array.intersection(all, Unmatched.rank(query, all, Struct.get('name'))), Array.isReadonlyArrayNonEmpty)),
        );
        const forms = Array.dedupeWith(
            Option.getOrElse(matched, Array.empty).map((row) =>
                ApplicationEntry.names(row, query)
                    ? row
                    : Option.getOrElse(
                          Array.findFirst(all, ({ product }) => product === row.product),
                          () => row,
                      ),
            ),
            Equivalence.mapInput(Equivalence.String, (row: ApplicationEntry) => row.product),
        );
        return Predicate.isTupleOf(forms, 1)
            ? forms[0]
            : yield* Unmatched.of({
                  query: Option.some(query),
                  ...Option.match(matched, {
                      onNone: () => ({ subject: 'application in the application folders, the Spotlight index, or the running applications', candidates: Array.dedupe(all.map(Struct.get('name'))) }),
                      onSome: () => ({ subject: 'single application', candidates: forms.map(Struct.get('name')) }),
                  }),
              });
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byIdentifier = Function.memoize((rows: readonly Instance[]) => Array.groupBy(Record.values(Instance.running(rows)), (each) => each.identifier));

// --- [EXPORTS] -------------------------------------------------------------------------

export { ApplicationEntry, Installation, InstallationListing, ScriptingCommand, ScriptingDictionary, ScriptingTerm };
