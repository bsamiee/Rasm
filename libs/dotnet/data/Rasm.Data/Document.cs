using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;
using NodaTime;

namespace Rasm.Data;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Envelope<T, TRaw> {
    public sealed record Decoded(T Value) : Envelope<T, TRaw>;

    public sealed record Absent : Envelope<T, TRaw>;

    public sealed record Newer(TRaw Raw) : Envelope<T, TRaw>;

    public Option<T> Present
        => this switch {
            Decoded { Value: var value } => Some(value),
            Absent or Newer => None,
        };
}

public sealed record Stored<T>(string Key, T Value, Revision Revision, Instant UpdatedAt, long ByteCount, Option<int> SchemaVersion);

public closed record DocumentEntry<T> {
    public sealed record Decoded(Stored<T> Stored) : DocumentEntry<T>;

    public sealed record Newer(Stored<EncodedBytes> Raw) : DocumentEntry<T>;

    public sealed record Older(Stored<EncodedBytes> Raw) : DocumentEntry<T>;

    public sealed record Corrupt(Stored<Unit> Metadata, Error Error) : DocumentEntry<T>;

    public sealed record Missing(string MissingKey) : DocumentEntry<T>;

    public string Key
        => this switch {
            Decoded { Stored: var stored } => stored.Key,
            Newer { Raw: var raw } => raw.Key,
            Older { Raw: var raw } => raw.Key,
            Corrupt { Metadata: var metadata } => metadata.Key,
            Missing { MissingKey: var key } => key,
        };

    public Option<Stored<T>> Present
        => this switch {
            Decoded { Stored: var stored } => Some(stored),
            Newer or Older or Corrupt or Missing => None,
        };
}

public closed record UpdateOutcome<T> {
    public sealed record Updated(T Value, Revision Revision) : UpdateOutcome<T>;

    public sealed record Incompatible(Stored<EncodedBytes> Raw) : UpdateOutcome<T>;

    public sealed record Conflicted(Stored<T> Remote, MergeOutcome<T>.Conflicted Conflict) : UpdateOutcome<T>;
}

public closed record MergeOutcome<T> {
    public sealed record Merged(T Value) : MergeOutcome<T>;

    public sealed record Conflicted(T Draft, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts) : MergeOutcome<T>;
}

public sealed record KeyRule<T> {
    internal KeyRule(Func<JsonTypeInfo, Fin<(string Pointer, string Key)>> resolve) => Resolve = resolve;

    internal Func<JsonTypeInfo, Fin<(string Pointer, string Key)>> Resolve { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class KeyRule {
    public static KeyRule<T> Of<T, TItem, TKey>(Expression<Func<T, IEnumerable<TItem>>> array, Expression<Func<TItem, TKey>> key)
        => new(info => from path in Members(array.Body).Filter(static path => !path.IsEmpty).ToFin(Fault.Of(DataReason.Invalid, (Rule: typeof(T), Array: array.ToString())))
                       from found in path.FoldM(
                               (Info: info, Pointer: ""),
                               (held, member) => Named(Element(held.Info), member)
                                   .Map(property => (Info: info.Options.GetTypeInfo(property.PropertyType), Pointer: $"{held.Pointer}/{Escaped(property.Name)}")))
                           .As()
                       from items in Fault.Unless(
                           found.Info is { Kind: JsonTypeInfoKind.Enumerable, ElementType: { } element } && typeof(TItem).IsAssignableFrom(element),
                           DataReason.Invalid,
                           (Rule: typeof(T), Array: array.ToString(), Item: typeof(TItem)))
                       from member in Members(key.Body).Filter(static path => path.Count is 1).Bind(static path => path.Head)
                           .ToFin(Fault.Of(DataReason.Invalid, (Rule: typeof(TItem), Key: key.ToString())))
                       from named in Named(Element(found.Info), member)
                       select (found.Pointer, named.Name));

    internal static string Escaped(string name) => name.Replace("~", "~0", StringComparison.Ordinal).Replace("/", "~1", StringComparison.Ordinal);

    private static Option<Seq<MemberInfo>> Members(Expression? node)
        => node switch {
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked or ExpressionType.TypeAs, Operand: var inner } => Members(inner),
            MemberExpression { Member: var member, Expression: var owner } => Members(owner).Map(path => path.Add(member)),
            MethodCallExpression { Arguments: [.., LambdaExpression { Body: var items }] } call => Nested(call, items),
            MethodCallExpression { Arguments: [.., UnaryExpression { NodeType: ExpressionType.Quote, Operand: LambdaExpression { Body: var items } }] } call => Nested(call, items),
            ParameterExpression => Some(Seq<MemberInfo>()),
            _ => None,
        };

    private static Option<Seq<MemberInfo>> Nested(MethodCallExpression call, Expression items)
        => from outer in Members(call.Object ?? call.Arguments[0])
           from inner in Members(items)
           select outer + inner;

    private static JsonTypeInfo Element(JsonTypeInfo info)
        => info switch {
            { Kind: JsonTypeInfoKind.Enumerable, ElementType: { } element } => info.Options.GetTypeInfo(element),
            _ => info,
        };

    private static Fin<JsonPropertyInfo> Named(JsonTypeInfo owner, MemberInfo member)
        => toSeq(owner.Properties)
            .Find(property => property.AttributeProvider is MemberInfo declared && declared.HasSameMetadataDefinitionAs(member))
            .ToFin(Fault.Of(DataReason.Invalid, (owner.Type, Member: member.Name)));
}

public static class Document {

    // --- [OPERATIONS]

    public static Fin<Envelope<T, TRaw>> Decode<T, TRaw>(TRaw raw, Func<TRaw, Fin<T>> decode, Option<int> version, Option<int> maximum, Option<int> minimum = default)
        => ValidRange(minimum, maximum).Bind(_ => version switch {
            _ when version.Exists(stored => maximum.Exists(limit => stored > limit)) => new Envelope<T, TRaw>.Newer(raw),
            _ when version.Exists(stored => minimum.Exists(limit => stored < limit)) => new Envelope<T, TRaw>.Absent(),
            _ => decode(raw).Map<Envelope<T, TRaw>>(static value => new Envelope<T, TRaw>.Decoded(value)),
        });

    public static Fin<DocumentEntry<T>> Interpret<T>(Stored<EncodedBytes> stored, StoreCodec<T> codec,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => ValidRange(minSchemaVersion, maxSchemaVersion).Map(_ => InterpretValid(stored, codec, maxSchemaVersion, minSchemaVersion));

    public static Operation<Option<Stored<EncodedBytes>>> Get(string collection, string key)
        => new(Replay.Idempotent, (target, _, _) => target.GetDocument(collection, key));

    public static Operation<Envelope<Stored<T>, Stored<EncodedBytes>>> Get<T>(string collection, string key, StoreCodec<T> codec,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => ValidRange(minSchemaVersion, maxSchemaVersion)
            .Reading((target, _) => target.GetDocument(collection, key).Then(found => IO.lift(found.Match(
                Some: stored => Decode(
                    stored,
                    raw => codec.Decode(raw.Value).Map(value => new Stored<T>(raw.Key, value, raw.Revision, raw.UpdatedAt, raw.ByteCount, raw.SchemaVersion)),
                    stored.SchemaVersion,
                    maxSchemaVersion,
                    minSchemaVersion),
                None: static () => new Envelope<Stored<T>, Stored<EncodedBytes>>.Absent()))));

    public static Operation<DocumentEntry<T>> Read<T>(string collection, string key, StoreCodec<T> codec,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => ValidRange(minSchemaVersion, maxSchemaVersion)
            .Reading((target, _) => target.GetDocument(collection, key).Then(found => IO.pure(found.Match<DocumentEntry<T>>(
                Some: stored => InterpretValid(stored, codec, maxSchemaVersion, minSchemaVersion),
                None: () => new DocumentEntry<T>.Missing(key)))));

    public static Operation<Revision> Put<T>(string collection, string key, T value, StoreCodec<T> codec, Option<Precondition> when = default, Option<int> schemaVersion = default)
        => Precondition.Change(when, () => codec.Encode(value), (target, content) => target.PutDocument(collection, key, content, schemaVersion, when), document: true);

    public static Operation<Revision> Put(string collection, string key, EncodedBytes content, Option<Precondition> when = default, Option<int> schemaVersion = default)
        => Precondition.Change<EncodedBytes, Revision>(when, () => content, (target, bytes) => target.PutDocument(collection, key, bytes, schemaVersion, when), document: true);

    public static Operation<bool> Delete(string collection, string key, Option<Precondition> when = default)
        => Precondition.Delete(when, target => target.DeleteDocument(collection, key, when), document: true);

    public static Operation<Seq<Stored<Unit>>> List(string collection, Option<Page> page = default) => Page.Listed(page, (target, stated) => target.ListDocuments(collection, stated));

    public static Operation<Seq<Stored<EncodedBytes>>> ListValues(string collection, Option<Page> page = default)
        => Page.Listed(page, (target, stated) => target.ListDocumentValues(collection, stated));

    public static Operation<Seq<DocumentEntry<T>>> ListValues<T>(string collection, StoreCodec<T> codec, Option<Page> page = default,
        Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default)
        => (page.IfNone(static () => new Page()).Validated(), ValidRange(minSchemaVersion, maxSchemaVersion))
            .Apply(static (valid, _) => valid)
            .As()
            .Reading((target, stated) => target.ListDocumentValues(collection, stated)
                .Then(rows => IO.pure(rows.Map(stored => InterpretValid(stored, codec, maxSchemaVersion, minSchemaVersion)).Strict())));

    public static IO<UpdateOutcome<T>> Update<T>(Store store, string collection, string key, StoreCodec<T> codec, Func<Option<T>, Fin<T>> edit,
        Option<int> schemaVersion = default, Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default, int maxAttempts = 8)
        => IO.lift((Fault.Unless(maxAttempts >= 1, DataReason.Invalid, (Collection: collection, Key: key, MaxAttempts: maxAttempts)),
                ValidRange(minSchemaVersion, maxSchemaVersion)).Apply(static (_, _) => unit).As())
            .Bind(_ => Monad.recur<IO, int, UpdateOutcome<T>>(1, attempt => store.Run(Read(collection, key, codec, maxSchemaVersion, minSchemaVersion)).Bind(entry => entry switch {
                DocumentEntry<T>.Newer { Raw: var raw } => IO.pure(Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                DocumentEntry<T>.Older { Raw: var raw } => IO.pure(Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                DocumentEntry<T>.Corrupt { Error: var error } => IO.fail<Next<int, UpdateOutcome<T>>>(error),
                DocumentEntry<T>.Missing => IO.lift(edit(None))
                    .Bind(value => store.Run(Put(collection, key, value, codec, Some<Precondition>(new Precondition.Absent()), schemaVersion))
                        .Map(revision => Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Updated(value, revision)))
                        .IfFail(error => attempt < maxAttempts && IsCasContention(error)
                            ? IO.pure(Next.Loop<int, UpdateOutcome<T>>(attempt + 1))
                            : IO.fail<Next<int, UpdateOutcome<T>>>(error))),
                DocumentEntry<T>.Decoded { Stored: var current } => IO.lift(edit(Some(current.Value)))
                    .Bind(value => store.Run(Put(collection, key, value, codec, Some<Precondition>(new Precondition.Matching(current.Revision)), schemaVersion || current.SchemaVersion))
                        .Map(revision => Next.Done<int, UpdateOutcome<T>>(new UpdateOutcome<T>.Updated(value, revision)))
                        .IfFail(error => attempt < maxAttempts && IsCasContention(error)
                            ? IO.pure(Next.Loop<int, UpdateOutcome<T>>(attempt + 1))
                            : IO.fail<Next<int, UpdateOutcome<T>>>(error))),
            })).As());

    public static IO<UpdateOutcome<T>> Update<T>(Store store, string collection, Stored<T> ancestor, T local, StoreCodec<T> codec, JsonTypeInfo<T> info,
        Seq<KeyRule<T>> keyRules = default, Option<int> schemaVersion = default, Option<int> maxSchemaVersion = default, Option<int> minSchemaVersion = default, int maxAttempts = 8)
        => IO.lift((Fault.Unless(maxAttempts >= 1, DataReason.Invalid, (Collection: collection, ancestor.Key, MaxAttempts: maxAttempts)),
                ValidRange(minSchemaVersion, maxSchemaVersion)).Apply(static (_, _) => unit).As())
            .Bind(_ => Monad.recur<IO, (int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(
                (1, local, ancestor.Revision, ancestor.SchemaVersion),
                state => store.Run(Put(collection, ancestor.Key, state.Candidate, codec, Some<Precondition>(new Precondition.Matching(state.Expected)), schemaVersion || state.Version))
                    .Map(revision => Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(new UpdateOutcome<T>.Updated(state.Candidate, revision)))
                    .IfFail(error => state.Attempt >= maxAttempts || !IsCasContention(error)
                        ? IO.fail<Next<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>>(error)
                        : store.Run(Read(collection, ancestor.Key, codec, maxSchemaVersion, minSchemaVersion)).Bind(entry => entry switch {
                            DocumentEntry<T>.Newer { Raw: var raw }
                                => IO.pure(Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                            DocumentEntry<T>.Older { Raw: var raw }
                                => IO.pure(Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(new UpdateOutcome<T>.Incompatible(raw))),
                            DocumentEntry<T>.Corrupt { Error: var corrupt }
                                => IO.fail<Next<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>>(corrupt),
                            DocumentEntry<T>.Missing
                                => IO.fail<Next<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>>(
                                    Fault.Of(DataReason.NotFound, (Collection: collection, ancestor.Key))),
                            DocumentEntry<T>.Decoded { Stored: var remote }
                                => IO.lift(Merge(ancestor.Value, local, remote.Value, info, keyRules)).Map(outcome => outcome switch {
                                    MergeOutcome<T>.Merged { Value: var merged }
                                        => Next.Loop<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(
                                            (state.Attempt + 1, merged, remote.Revision, remote.SchemaVersion)),
                                    MergeOutcome<T>.Conflicted conflict
                                        => Next.Done<(int Attempt, T Candidate, Revision Expected, Option<int> Version), UpdateOutcome<T>>(
                                            new UpdateOutcome<T>.Conflicted(remote, conflict)),
                                }),
                        }))).As());

    private static Fin<Unit> ValidRange(Option<int> minimum, Option<int> maximum)
        => Fault.Unless(
            !minimum.Exists(low => maximum.Exists(high => low > high)),
            DataReason.Invalid,
            (MinSchemaVersion: minimum, MaxSchemaVersion: maximum));

    private static bool IsCasContention(Error error)
        => DataReason.All(error, static reason => reason == DataReason.Conflict || reason == DataReason.Taken || reason == DataReason.NotFound || reason == DataReason.Contended);

    private static DocumentEntry<T> InterpretValid<T>(Stored<EncodedBytes> stored, StoreCodec<T> codec,
        Option<int> maxSchemaVersion, Option<int> minSchemaVersion)
        => stored.SchemaVersion switch {
            _ when stored.SchemaVersion.Exists(version => maxSchemaVersion.Exists(limit => version > limit)) => new DocumentEntry<T>.Newer(stored),
            _ when stored.SchemaVersion.Exists(version => minSchemaVersion.Exists(limit => version < limit)) => new DocumentEntry<T>.Older(stored),
            _ => codec.Decode(stored.Value).Match<DocumentEntry<T>>(
                Succ: value => new DocumentEntry<T>.Decoded(new Stored<T>(stored.Key, value, stored.Revision, stored.UpdatedAt, stored.ByteCount, stored.SchemaVersion)),
                Fail: error => new DocumentEntry<T>.Corrupt(new Stored<Unit>(stored.Key, unit, stored.Revision, stored.UpdatedAt, stored.ByteCount, stored.SchemaVersion), error)),
        };

    // --- [MERGES]

    public static Fin<MergeOutcome<T>> Merge<T>(T ancestor, T local, T remote, JsonTypeInfo<T> info, Seq<KeyRule<T>> keyRules = default)
        => from resolved in keyRules.Traverse(rule => rule.Resolve(info)).As()
           let distinct = resolved.Distinct().Strict()
           from unique in Fault.Unless(distinct.Count == distinct.Map(static rule => rule.Pointer).Distinct().Count, DataReason.Invalid, resolved)
           let rules = toMap(distinct)
           from trees in Try.lift(() => (Ancestor: JsonSerializer.SerializeToNode(ancestor, info), Local: JsonSerializer.SerializeToNode(local, info),
                   Remote: JsonSerializer.SerializeToNode(remote, info)))
               .Run()
               .MapFail(error => Fault.Of(DataReason.Invalid, typeof(T), inner: error))
           let merged = Merged(rules, "", Some(""), new Side.Held(trees.Ancestor), new Side.Held(trees.Local), new Side.Held(trees.Remote)).Run()
           from draft in Try.lift(() => Optional(merged.Value.Node.Deserialize(info)))
               .Run()
               .MapFail(error => Fault.Of(DataReason.Unreadable, typeof(T), inner: error))
               .Bind(found => found.ToFin(Fault.Of(DataReason.Unreadable, typeof(T))))
           select merged.Conflicts switch {
               { IsEmpty: true } => (MergeOutcome<T>)new MergeOutcome<T>.Merged(draft),
               var conflicts => new MergeOutcome<T>.Conflicted(draft, conflicts),
           };

    private static Trampoline<(Side Value, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts)> Merged(
        Map<string, string> rules, string pointer, Option<string> schema, Side ancestor, Side local, Side remote)
        => (Keyed(schema.Bind(rules.Find), schema, ancestor, local, remote) ||
                (from mine in Properties(local)
                 from theirs in Properties(remote)
                 from held in Based(ancestor, Properties)
                 let children = Aligned((held + mine + theirs).Map(static row => row.Name), toHashMap(held), toHashMap(mine), toHashMap(theirs))
                 where children
                     .Filter(static child => child.Name is ['$', ..])
                     .ForAll(child => child.Local.Same(child.Remote) && (ancestor is Side.Absent || child.Ancestor.Same(child.Local)))
                 select new Split(
                     children,
                     name => schema.Map(path => $"{path}/{KeyRule.Escaped(name)}"),
                     static drafts => new JsonObject(drafts.Map(static draft => KeyValuePair.Create(draft.Name, draft.Node))))))
            .Map(split => MergedChildren(rules, pointer, split, 0, [], []))
            .IfNone(() => Trampoline.Pure<(Side Value, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts)>(
                (local.Same(ancestor), remote.Same(ancestor) || remote.Same(local)) switch {
                    (_, true) => (local.Cloned, []),
                    (true, false) => (remote.Cloned, []),
                    (false, false) => (local.Cloned, [(pointer, ancestor.Text, local.Text, remote.Text)]),
                }));

    private static Trampoline<(Side Value, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts)> MergedChildren(
        Map<string, string> rules,
        string pointer,
        Split split,
        int index,
        Seq<(string Name, JsonNode? Node)> kept,
        Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> conflicts)
        => index >= split.Children.Count
            ? Trampoline.Pure<(Side Value, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts)>(
                (new Side.Held(split.Rebuild(kept)), conflicts))
            : Trampoline.More(() => {
                (string name, Side childAncestor, Side childLocal, Side childRemote) = split.Children[index];
                return Merged(rules, $"{pointer}/{KeyRule.Escaped(name)}", split.Schema(name), childAncestor, childLocal, childRemote)
                    .Bind(child => MergedChildren(
                        rules,
                        pointer,
                        split,
                        index + 1,
                        child.Value switch {
                            Side.Held { Value: var value } => kept.Add((name, value)),
                            Side.Absent => kept,
                        },
                        conflicts + child.Conflicts));
            });

    private static Option<Split> Keyed(Option<string> key, Option<string> schema, Side ancestor, Side local, Side remote)
        => from name in key
           from mine in Elements(local, name)
           from theirs in Elements(remote, name)
           from held in Based(ancestor, side => Elements(side, name))
           select new Split(
               Aligned(
                   Ordered(held.Map(static row => row.Name), mine.Map(static row => row.Name), theirs.Map(static row => row.Name)),
                   toHashMap(held),
                   toHashMap(mine),
                   toHashMap(theirs)),
               _ => schema,
               static drafts => new JsonArray([.. drafts.Map(static draft => draft.Node)]));

    private static Option<Seq<(string Name, Side Child)>> Based(Side ancestor, Func<Side, Option<Seq<(string Name, Side Child)>>> read)
        => ancestor switch {
            Side.Absent => Some(Seq<(string Name, Side Child)>()),
            Side.Held => read(ancestor),
        };

    private static Option<Seq<(string Name, Side Child)>> Elements(Side side, string key)
        => side.Node switch {
            JsonArray elements => toSeq(elements)
                .Traverse(element => element is JsonObject keyed && keyed.TryGetPropertyValue(key, out JsonNode? id)
                    ? Some((Name: id?.ToJsonString() ?? "null", Child: (Side)new Side.Held(keyed)))
                    : None)
                .As()
                .Filter(static rows => rows.Map(static row => row.Name).Distinct().Count == rows.Count),
            _ => None,
        };

    private static Option<Seq<(string Name, Side Child)>> Properties(Side side)
        => side.Node switch {
            JsonObject fields => Some(toSeq(fields).Map(static field => (Name: field.Key, Child: (Side)new Side.Held(field.Value)))),
            _ => None,
        };

    private static Seq<string> Ordered(Seq<string> ancestor, Seq<string> local, Seq<string> remote) {
        LanguageExt.HashSet<string> original = toHashSet(ancestor);
        LanguageExt.HashSet<string> mine = toHashSet(local);
        LanguageExt.HashSet<string> theirs = toHashSet(remote);
        bool remoteMoved = local.Filter(original.Contains) == ancestor.Filter(mine.Contains) && remote.Filter(original.Contains) != ancestor.Filter(theirs.Contains);
        (Seq<string> spine, Seq<string> grafts, LanguageExt.HashSet<string> held) = remoteMoved ? (remote, local, theirs) : (local, remote, mine);
        HashMap<Option<string>, Seq<string>> runs = grafts
            .Fold(
                (Anchor: Option<string>.None, Runs: HashMap<Option<string>, Seq<string>>()),
                (state, key) => held.Contains(key) ? (Some(key), state.Runs) : (state.Anchor, state.Runs.AddOrUpdate(state.Anchor, run => run.Add(key), Seq(key))))
            .Runs;
        return runs.Find(Option<string>.None).IfNone(Seq<string>()) + spine.Bind(key => key.Cons(runs.Find(Some(key)).IfNone(Seq<string>())));
    }

    private static Seq<(string Name, Side Ancestor, Side Local, Side Remote)> Aligned(Seq<string> names, HashMap<string, Side> ancestor, HashMap<string, Side> local,
        HashMap<string, Side> remote) => names.Distinct().Map(name => (name, Found(ancestor, name), Found(local, name), Found(remote, name)));

    private static Side Found(HashMap<string, Side> side, string name) => side.Find(name).IfNone(static () => new Side.Absent());

    // --- [TREES]

    private closed record Side {
        internal JsonNode? Node
            => this switch {
                Held { Value: var value } => value,
                Absent => null,
            };

        internal Side Cloned
            => this switch {
                Held { Value: var value } => new Held(value?.DeepClone()),
                Absent absent => absent,
            };

        internal Option<string> Text
            => this switch {
                Held { Value: var value } => Some(value?.ToJsonString() ?? "null"),
                Absent => None,
            };

        internal bool Same(Side other)
            => (this, other) switch {
                (Held { Value: var left }, Held { Value: var right }) => JsonNode.DeepEquals(left, right),
                (Absent, Absent) => true,
                (Held, Absent) or (Absent, Held) => false,
            };

        internal sealed record Held(JsonNode? Value) : Side;

        internal sealed record Absent : Side;
    }

    private sealed record Split(Seq<(string Name, Side Ancestor, Side Local, Side Remote)> Children, Func<string, Option<string>> Schema,
        Func<Seq<(string Name, JsonNode? Node)>, JsonNode> Rebuild);
}

public static class KeyValue {
    public static Operation<Option<(EncodedBytes Value, Revision Revision)>> Get(string keyspace, string key)
        => new(Replay.Idempotent, (target, _, _) => target.GetValue(keyspace, key));

    public static Operation<Option<(T Value, Revision Revision)>> Get<T>(string keyspace, string key, StoreCodec<T> codec)
        => Get(keyspace, key).MapFin(found => found
            .Traverse(held => codec.Decode(held.Value).Map(value => (Value: value, held.Revision)))
            .As());

    public static Operation<Revision> Set<T>(string keyspace, string key, T value, StoreCodec<T> codec, Option<Precondition> when = default,
        Option<NodaTime.Duration> expiry = default) => Set(keyspace, key, () => codec.Encode(value), when, expiry);

    public static Operation<Revision> Set(string keyspace, string key, EncodedBytes value, Option<Precondition> when = default, Option<NodaTime.Duration> expiry = default)
        => Set(keyspace, key, () => value, when, expiry);

    private static Operation<Revision> Set(string keyspace, string key, Func<Fin<EncodedBytes>> encode, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Precondition.Change(
            when,
            () => Fault.Unless(expiry.ForAll(static span => span > NodaTime.Duration.Zero), DataReason.Invalid, (Key: key, Expiry: expiry)).Bind(_ => encode()),
            (target, bytes) => target.SetValue(keyspace, key, bytes, when, expiry));

    public static Operation<bool> Remove(string keyspace, string key, Option<Precondition> when = default) => Precondition.Delete(when, target => target.RemoveValue(keyspace, key, when));

    public static Operation<Seq<string>> Scan(string keyspace, Option<Page> page = default) => Page.Listed(page, (target, stated) => target.ScanValues(keyspace, stated));
}
