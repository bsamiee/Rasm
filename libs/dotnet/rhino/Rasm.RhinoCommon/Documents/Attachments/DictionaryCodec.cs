using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Attachments;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DictionaryCodec<T>(Either<Type, string> Key, int Version, Func<T, Fin<ArchivableDictionary>> Encode, Func<ArchivableDictionary, Fin<T>> Decode) {
    private const string Placement = nameof(Placement);

    public string Name => Key.IfLeft(static type => type.Name);
    public Option<Func<T, Transform, Fin<T>>> Transformed { get; init; }
    public Seq<Func<ArchivableDictionary, Fin<ArchivableDictionary>>> Upgrades { get; init; }

    private Fin<T> Followed(T value, Transform saved, Transform current)
        => Transformed.Filter(_ => saved != current).Match(
            Some: follow => Fault.Unless(saved.TryGetInverse(out Transform back), RhinoReason.Unsupported, (Name, saved)).Bind(_ => follow(value, current * back)),
            None: () => value);

    // --- [DICTIONARIES]

    public Fin<ArchivableDictionary> ToDictionary(T value)
        => Encode(value).Bind(encoded => Fault.Unless(!encoded.ContainsKey(Placement), RhinoReason.Taken, (Name, Placement))
            .Map(_ => ignore((encoded.Name, encoded.Version) = (Name, Version)).Return(encoded)));

    public Fin<Envelope<T, ArchivableDictionary>> FromDictionary(ArchivableDictionary stored)
        => Document.Decode(
            stored,
            held => Upgrades.Skip(Upgrades.Count + held.Version - Version).FoldM(held, static (current, upgrade) => upgrade(current)).As().Bind(Decode),
            stored.Version, maximum: Version, minimum: Version - Upgrades.Count);

    public Error Refusal(ArchivableDictionary stored) => Fault.Of(RhinoReason.Unreadable, (Name, Stored: stored.Version, Current: Version));

    internal Fin<Option<T>> Read(ArchivableDictionary source, Transform placement)
        => source.Find<ArchivableDictionary>(Name).Bind(found => found.Match(
            Some: stored => Decoded(stored, placement), None: static () => Option<T>.None));

    private Fin<Option<T>> Decoded(ArchivableDictionary stored, Transform placement)
        => FromDictionary(stored).Bind(record => record switch {
            Envelope<T, ArchivableDictionary>.Decoded { Value: var value } => stored.Find<Transform>(Placement)
                .Bind(saved => Followed(value, saved.IfNone(Transform.Identity), placement)).Map(Some),
            Envelope<T, ArchivableDictionary>.Absent => Option<T>.None,
            Envelope<T, ArchivableDictionary>.Newer { Raw: var raw } => Refusal(raw),
        });

    internal Fin<Unit> Write(ArchivableDictionary target, Option<T> value, Transform placement)
        => from held in target.Find<ArchivableDictionary>(Name)
           from writable in held.Filter(stored => stored.Version > Version).Match<Fin<Unit>>(Some: stored => Refusal(stored), None: static () => unit)
           from written in value.Match(
               Some: state => from record in ToDictionary(state)
                              from placed in Fault.Unless(placement == Transform.Identity || record.Set(Placement, placement), RhinoReason.Declined, Name)
                              from stored in target.Put(Name, record)
                              select unit,
               None: () => target.Erase(Name))
           select written;

    // --- [OWNERS]

    public Fin<Option<T>> Read(CommonObject owner)
        => (owner is RhinoObject placed ? placed.Attributes : owner).SharedDictionary.Match(
            Some: shared => Read(shared.Dictionary, shared.Transform),
            None: static () => Option<T>.None);

    public Step<TOwner> Save<TOwner>(T value) where TOwner : CommonObject
        => Step.Write<TOwner>(owner => IO.lift(() => Write(owner, Some(value)))) with {
            Holds = owner => Read(owner).Exists(held => held == Some(value)),
        };

    public Step<TOwner> Edit<TOwner>(Func<Option<T>, Fin<Option<T>>> change) where TOwner : CommonObject
        => Step.Write<TOwner>(owner => IO.lift(() => Read(owner).Bind(change).Bind(next => Write(owner, next)))) with {
            Holds = owner => Read(owner).Exists(held => change(held).Exists(next => next == held)),
        };

    private Fin<Unit> Write(CommonObject owner, Option<T> value)
        => owner is RhinoObject
            ? Fault.Of(RhinoReason.Unwritable, (Name, owner.GetType()))
            : (value.IsSome && owner.UserDictionary is null ? None : owner.SharedDictionary).Match(
                Some: shared => Write(shared.Dictionary, value, shared.Transform),
                None: () => Fault.Unless(value.IsNone, RhinoReason.Unwritable, (Name, owner.GetType())));

    // --- [DOCUMENTS]

    public IO<Seq<Guid>> Save(RhinoDoc doc, ObjectTarget target, T value, Option<ObjectModes> modes = default)
        => ObjectEdits.Attributes(doc, target, _ => [Save<ObjectAttributes>(value)], modes);

    public IO<Seq<Guid>> Edit(RhinoDoc doc, ObjectTarget target, Func<Option<T>, Fin<Option<T>>> change, Option<ObjectModes> modes = default)
        => ObjectEdits.Attributes(doc, target, _ => [Edit<ObjectAttributes>(change)], modes);

    public IO<Seq<(Seq<Guid> Path, Fin<T> Value)>> Read(RhinoDoc doc, ObjectTarget target, bool nested = false) {
        Func<RhinoObject, Fin<Option<T>>> read = memoUnsafe((RhinoObject held) => Read(held));
        return target.In(doc)
            .Bind(found => Instances.Placed(found, _ => nested ? BlockEntry.Keep | BlockEntry.Open : BlockEntry.Keep))
            .Map(pieces => pieces.Choose(piece => read(piece.Object).Match(
                Succ: held => held.Map(value => (piece.Path, Value: Followed(value, Transform.Identity, piece.Placement))),
                Fail: error => Some((piece.Path, Value: Fin.Fail<T>(error))))).Strict())
            .OnMainThread;
    }

    // --- [ARCHIVES]

    public IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, T value)
        => IO.lift(() => ToDictionary(value)).Bind(dictionary => AttachedData.Write(writer, typeCode, dictionary));

    public IO<Envelope<T, ArchivableDictionary>> Read(BinaryArchiveReader reader, uint typeCode)
        => (from chunk in use(
                IO.lift(() => Fault.Unless(reader.BeginRead3dmChunk(typeCode, out _, out _), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => reader.EndRead3dmChunk(suppressPartiallyReadChunkWarning: true)))
            from dictionary in IO.lift(() => AttachedData.Dictionary(reader, typeCode))
            from record in IO.lift(() => FromDictionary(dictionary))
            select record).Bracket();
}

public sealed record DictionaryOwner(IO<ArchivableDictionary> Read, Func<Func<ArchivableDictionary, Fin<Unit>>, IO<Unit>> Edit) {
    public Option<HostEvent<Unit>> Changed { get; init; }

    public IO<Option<T>> Load<T>(DictionaryCodec<T> codec) => Read.Bind(source => IO.lift(() => codec.Read(source, Transform.Identity)));
    public IO<Unit> Save<T>(DictionaryCodec<T> codec, T value) => Edit(target => codec.Write(target, Some(value), Transform.Identity));
    public IO<Unit> Remove<T>(DictionaryCodec<T> codec) => Edit(target => codec.Write(target, None, Transform.Identity));
}

public sealed record Placed<T>(Point3d Origin, Vector3d X, Vector3d Y, Vector3d Z, T Value) {
    internal static DictionaryCodec<Seq<Placed<T>>> Codec { get; } = DictionaryCodec.Placements<T>(typeof(T), version: 1);

    public Transform ToModel => Transform.ChangeBasis(Origin, X, Y, Z, Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis);

    internal Placed<T> Moved(Transform motion) => this with { Origin = motion * Origin, X = motion * X, Y = motion * Y, Z = motion * Z };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DictionaryCodec {
    public static DictionaryCodec<T> Of<T>(Either<Type, string> name, int version, StoreCodec<T> codec)
        => new(
            name, version,
            value => from encoded in codec.Encode(value)
                     let target = new ArchivableDictionary()
                     from stored in Fault.Unless(target.Set(Entry(encoded.Kind), encoded.Bytes.ToArray()), RhinoReason.Declined, encoded.Kind)
                     select target,
            stored => stored.Required<byte[]>(Entry(codec.Kind)).Bind(bytes => codec.Decode(new EncodedBytes(codec.Kind, bytes))));

    public static DictionaryCodec<T> Json<T>(Either<Type, string> name, int version, params Seq<Func<JsonNode, Fin<JsonNode>>> upgrades) {
        DictionaryCodec<T> codec = Of<T>(name, version, RhinoJson.Info<T>());
        return codec with { Upgrades = upgrades.Map(step => fun((ArchivableDictionary stored) => Upgraded(codec.Name, stored, step))).Strict() };
    }

    public static DictionaryCodec<Seq<Placed<T>>> Placements<T>() => Placed<T>.Codec;

    public static DictionaryCodec<Seq<Placed<T>>> Placements<T>(Either<Type, string> name, int version, params Seq<Func<JsonNode, Fin<JsonNode>>> upgrades)
        => Json<Seq<Placed<T>>>(name, version, upgrades) with {
            Transformed = Some<Func<Seq<Placed<T>>, Transform, Fin<Seq<Placed<T>>>>>(static (values, motion) => values.Map(value => value.Moved(motion)).Strict()),
        };

    private static Fin<ArchivableDictionary> Upgraded(string name, ArchivableDictionary stored, Func<JsonNode, Fin<JsonNode>> step)
        => from bytes in stored.Required<byte[]>(Entry(CodecKind.Json))
           from node in RhinoJson.Decoded(name, () => JsonNode.Parse(bytes))
           from next in step(node)
           let target = new ArchivableDictionary()
           from written in target.Put(Entry(CodecKind.Json), JsonSerializer.SerializeToUtf8Bytes(next, RhinoJson.Options))
           select target;

    private static string Entry(CodecKind kind) => kind.Map(json: nameof(CodecKind.Json), msgPack: nameof(CodecKind.MsgPack), cbor: nameof(CodecKind.Cbor));
}

public static class AttachedData {

    // --- [DICTIONARIES]

    extension(CommonObject owner) {
        public Fin<Seq<Placed<T>>> Placements<T>() => Placed<T>.Codec.Read(owner).Map(static held => held.IfNone([]));

        internal Option<SharedUserDictionary> SharedDictionary
            => owner.HasUserData && owner.UserData.Find(typeof(SharedUserDictionary)) is SharedUserDictionary shared ? Some(shared) : None;

        public ArchivableDictionary AttachedDictionary
            => owner.SharedDictionary.Map(static shared => shared.Dictionary).IfNone(static () => new ArchivableDictionary());
    }

    extension(ArchivableDictionary dictionary) {
        public Fin<Option<T>> Find<T>(string key) where T : notnull
            => (dictionary.TryGetValue(key, out object held), held, typeof(T).IsEnum) switch {
                (false, _, _) => Option<T>.None,
                (true, string or byte or sbyte or short or ushort or int or uint or long or ulong, true) =>
                    Enum.TryParse(typeof(T), Convert.ToString(held, CultureInfo.InvariantCulture), ignoreCase: true, out object? parsed)
                    && (Enum.IsDefined(typeof(T), parsed) || typeof(T).IsDefined(typeof(FlagsAttribute), inherit: false))
                        ? Conversions.Cast<T>(parsed, key).Map(Some)
                        : Fault.Of(RhinoReason.Mismatched, (key, held, typeof(T))),
                (true, _, _) => Conversions.Cast<T>(held, key).Map(Some),
            };

        public Fin<T> Required<T>(string key) where T : notnull => dictionary.Find<T>(key).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, key)));

        public Fin<Unit> Put<T>(string key, T value) where T : notnull {
            Fin<bool> accepted = value switch {
                bool held => dictionary.Set(key, held),
                byte held => dictionary.Set(key, held),
                sbyte held => dictionary.Set(key, held),
                short held => dictionary.Set(key, held),
                ushort held => dictionary.Set(key, held),
                int held => dictionary.Set(key, held),
                uint held => dictionary.Set(key, held),
                long held => dictionary.Set(key, held),
                float held => dictionary.Set(key, held),
                double held => dictionary.Set(key, held),
                Guid held => dictionary.Set(key, held),
                string held => dictionary.Set(key, held),
                Color held => dictionary.Set(key, held),
                System.Drawing.Point held => dictionary.Set(key, held),
                PointF held => dictionary.Set(key, held),
                Rectangle held => dictionary.Set(key, held),
                RectangleF held => dictionary.Set(key, held),
                Size held => dictionary.Set(key, held),
                SizeF held => dictionary.Set(key, held),
                System.Drawing.Font held => dictionary.Set(key, held),
                Interval held => dictionary.Set(key, held),
                Point2d held => dictionary.Set(key, held),
                Point3d held => dictionary.Set(key, held),
                Point4d held => dictionary.Set(key, held),
                Vector2d held => dictionary.Set(key, held),
                Vector3d held => dictionary.Set(key, held),
                BoundingBox held => dictionary.Set(key, held),
                Ray3d held => dictionary.Set(key, held),
                Transform held => dictionary.Set(key, held),
                Plane held => dictionary.Set(key, held),
                Line held => dictionary.Set(key, held),
                Point3f held => dictionary.Set(key, held),
                Vector3f held => dictionary.Set(key, held),
                ArchivableDictionary held => dictionary.Set(key, held),
                MeshingParameters held => dictionary.Set(key, held),
                GeometryBase held => dictionary.Set(key, held),
                ObjRef held => dictionary.Set(key, held),
                IEnumerable<bool> held => dictionary.Set(key, held),
                IEnumerable<byte> held => dictionary.Set(key, held),
                IEnumerable<sbyte> held => dictionary.Set(key, held),
                IEnumerable<short> held => dictionary.Set(key, held),
                IEnumerable<int> held => dictionary.Set(key, held),
                IEnumerable<float> held => dictionary.Set(key, held),
                IEnumerable<double> held => dictionary.Set(key, held),
                IEnumerable<Guid> held => dictionary.Set(key, held),
                IEnumerable<string> held => dictionary.Set(key, held),
                IEnumerable<ObjRef> held => dictionary.Set(key, held),
                IEnumerable<GeometryBase> held => dictionary.Set(key, held),
                Enum held => dictionary.Set(key, held.ToString()),
                _ => Fault.Of(RhinoReason.Mismatched, (key, typeof(T))),
            };
            return accepted.Bind(set => Fault.Unless(set, RhinoReason.Declined, key));
        }

        public Fin<Unit> Erase(string key)
            => Fault.Unless(!dictionary.ContainsKey(key) || (dictionary.Set(key, val: false) && dictionary.Remove(key)), RhinoReason.Unwritable, key);
    }

    // --- [ARCHIVES]

    public static IO<Seq<T>> Read<T>(File3dm archive, Guid plugIn, Func<BinaryArchiveReader, IO<T>> read)
        => from environment in IO.env
           from entries in IO.lift(() => Conversions.Rows(archive.PlugInData).Filter(data => data.PlugInId == plugIn).Strict())
           from values in entries.MapM(entry => Calls.Answered<T>(answer => IO.lift(() => Fault.Unless(
               archive.PlugInData.TryRead(entry, (_, reader) => {
                   answer(read(reader).RunSafe(environment)
                       .Bind(value => Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, plugIn).Map(_ => value)));
                   return true;
               }),
               RhinoReason.Unreadable, plugIn))))
           select values;

    internal static Fin<ArchivableDictionary> Dictionary(BinaryArchiveReader reader, object subject)
        => Try.lift(reader.ReadDictionary).Run().Bind(stored => Fault.Unless(!reader.ReadErrorOccured, RhinoReason.Unreadable, subject).Bind(_ => Conversions.Required(stored, subject: subject)));

    internal static IO<Unit> Write(BinaryArchiveWriter writer, uint typeCode, ArchivableDictionary dictionary)
        => use(IO.lift(() => Fault.Unless(writer.BeginWrite3dmChunk(typeCode, majorVersion: 1, minorVersion: 0), RhinoReason.Declined, typeCode)),
                _ => Calls.Accepted(() => writer.EndWrite3dmChunk() && !writer.WriteErrorOccured))
            .Bind(_ => IO.lift(() => {
                writer.WriteDictionary(dictionary);
                return Fault.Unless(!writer.WriteErrorOccured, RhinoReason.Unwritable, typeCode);
            }))
            .Bracket();

    // --- [USER_DATA]

    public static IO<Unit> Copy(CommonObject source, CommonObject destination)
        => Hosted(source, destination, IO.lift(() => UserData.Copy(source, destination)));

    public static IO<Unit> Move(CommonObject source, CommonObject destination, bool append)
        => Hosted(source, destination, IO.lift(() => UserData.MoveUserDataFrom(source)).Bind(id =>
            id == Guid.Empty
                ? unitIO
                : IO.lift(() => UserData.MoveUserDataTo(destination, id, append))
                    .Catch(error => IO.lift(() => UserData.MoveUserDataTo(source, id, append: true))
                        .Catch(rollback => IO.fail<Unit>(Error.Many(error, rollback)))
                        >> IO.fail<Unit>(error))));

    private static IO<T> Hosted<T>(CommonObject first, CommonObject second, IO<T> work)
        => IO.lift(() => first.IsDocumentControlled || second.IsDocumentControlled).Bind(hosted => hosted ? work.OnMainThread : work).Uninterrupted;
}
