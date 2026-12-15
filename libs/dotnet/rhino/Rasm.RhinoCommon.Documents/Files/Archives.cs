using System.Collections.Generic;
using System.Drawing;
using System.Text;
using System.Text.Json.Nodes;
using LanguageExt.ClassInstances;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Documents;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ArchiveSource {
    public sealed record Located(FilePath Path) : ArchiveSource {
        public Option<(File3dm.TableTypeFilter Tables, File3dm.ObjectTypeFilter Objects)> Filter { get; init; }
    }

    public sealed record Buffered(ReadOnlyMemory<byte> Bytes) : ArchiveSource;

    public sealed record Blank : ArchiveSource;

    public static implicit operator ArchiveSource(FilePath path) => new Located(path);

    internal IO<ArchiveRead> Opened
        => this switch {
            Located { Path: var path, Filter: var filter } => path.Existing
                .Bind(_ => IO.lift(() => filter.Match<(File3dm? Model, string Log)>(
                    Some: held => (File3dm.ReadWithLog(path, held.Tables, held.Objects, out string log), log),
                    None: () => (File3dm.ReadWithLog(path, out string log), log))))
                .Bind(read => IO.lift(Optional(read.Model)
                    .Map(model => new ArchiveRead(model, Conversions.Present(read.Log)))
                    .ToFin(Fault.Of(RhinoReason.Unreadable, path, inner: Error.New(read.Log))))),
            Buffered { Bytes: var bytes } => IO.lift(() => Optional(File3dm.FromByteArray(bytes.ToArray()))
                .Map(static model => new ArchiveRead(model, None))
                .ToFin(Fault.Of(RhinoReason.Unreadable, bytes.Length))),
            Blank => IO.lift(static () => new ArchiveRead(new File3dm(), None)),
        };
}

public sealed record ArchiveRead(File3dm Model, Option<string> Log);

public sealed record ArchiveHeader(FilePath Path) {
    public IO<int> Version => Read<int>(static path => File3dm.ReadArchiveVersion(path));

    public IO<string> Notes => Read<string>(static path => Conversions.Present(File3dm.ReadNotes(path)).IfNone(string.Empty));

    public IO<(string Name, string Url, string Details)> Application
        => Read<(string Name, string Url, string Details)>(static path => {
            File3dm.ReadApplicationData(path, out string name, out string url, out string details);
            return (name, url, details);
        });

    public IO<(string CreatedBy, string EditedBy, int Revision, LocalDateTime Created, LocalDateTime Edited)> Revisions
        => Read<(string CreatedBy, string EditedBy, int Revision, LocalDateTime Created, LocalDateTime Edited)>(static path =>
            File3dm.ReadRevisionHistory(path, out string createdBy, out string editedBy, out int revision, out DateTime created, out DateTime edited)
                ? (createdBy, editedBy, revision, LocalDateTime.FromDateTime(created), LocalDateTime.FromDateTime(edited))
                : Fault.Of(RhinoReason.Declined, path));

    public IO<Option<EarthAnchor>> EarthAnchor
        => Path.Existing
            .Bind(static path => use(() => File3dm.ReadEarthAnchorPoint(path)))
            .Bind(static anchor => IO.lift(anchor.Placed.Traverse(static placed => GeoCoordinate.From(placed.EarthBasepointLatitude, placed.EarthBasepointLongitude)
                .Map(place => new EarthAnchor(
                    new EarthLocation(place, UnitsNet.Length.FromMeters(Quantities.Exact(placed.EarthBasepointElevation))),
                    placed.EarthBasepointElevationCoordinateSystem,
                    placed.GetModelCompass()) { Name = placed.Name, Description = placed.Description })).As()))
            .Bracket();

    public IO<Seq<ViewInfo>> PageViews => Read<Seq<ViewInfo>>(static path => Conversions.Rows(File3dm.ReadPageViews(path)));

    public IO<Seq<DimensionStyle>> DimensionStyles => Read<Seq<DimensionStyle>>(static path => Conversions.Rows(File3dm.ReadDimensionStyles(path)));

    public IO<Option<Bitmap>> Preview => Read<Option<Bitmap>>(static path => Optional(File3dm.ReadPreviewImage(path)));

    public IO<T> Settings<T>(Func<File3dmSettings, IO<T>> read)
        => Path.Existing
            .Bind(static path => use(IO.lift(() => Optional(File3dm.ReadSettings(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path)))))
            .Bind(model => read(model.Settings))
            .Bracket();

    private IO<T> Read<T>(Func<string, Fin<T>> read) => Path.Existing.Bind(path => IO.lift(() => read(path)));
}

public sealed record ObjectFinding(Guid Id, Option<string> Log);

public sealed record ArchiveAudit(bool Sound, int Repaired, string Errors, Seq<int> Warnings);

public sealed record ArchiveAddress(FilePath Path) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(() => File.Exists(Path) ? new ArchiveSource.Located(Path) : (ArchiveSource)new ArchiveSource.Blank())
            .Bind(static source => source.Opened)
            .Map(StoreInterpreter (read) => new ArchiveInterpreter(now, Path, read.Model));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ArchiveInterpreter(IO<Instant> now, FilePath path, File3dm model) : StoreInterpreter(now) {
    private const string SchemaKey = "schema";
    private const string AtKey = "at";
    private const string ContentKey = "content";

    private readonly Atom<bool> _changed = Atom(false);

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key, Option<int> maxVersion)
        => KeyName.Validated(collection).Map(section => UserText.Read(model, Some(section))
            .Bind(held => IO.lift(held.Find(key).Traverse(text => Opened(key, text)).As()))
            .Map(found => found.Map(entry => entry.Schema.Filter(schema => maxVersion.Exists(max => schema > max)).Match(
                Some: Stored<EncodedBytes> (version) => new Stored<EncodedBytes>.Newer(key, version, entry.Content, entry.Revision, entry.At, entry.Content.Bytes.Length),
                None: () => new Stored<EncodedBytes>.Current(key, entry.Content, entry.Revision, entry.At, entry.Content.Bytes.Length, entry.Schema))))
            .Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => (when, content) switch {
            ( { IsSome: true }, _) or (_, EncodedBytes.MsgPack or EncodedBytes.Cbor)
                => Fault.Of(DataReason.Unsupported, (path, Collection: collection, Key: key, When: when, Content: content.GetType())),
            (_, EncodedBytes.Json { Bytes: var bytes }) =>
                from section in KeyName.Validated(collection)
                from node in Try.lift(() => JsonNode.Parse(bytes.Span)).Run().MapFail(error => Fault.Of(DataReason.Unreadable, (path, Collection: collection, Key: key), inner: error))
                from revision in Revision.From(ContentDigest.Compute(DigestKind.XxHash128, Canonical(node)).Hex)
                select (from at in Now
                        from written in Written(section, key, Some(new JsonObject([
                            .. version.Map(static schema => KeyValuePair.Create<string, JsonNode?>(SchemaKey, schema)).ToSeq(),
                            KeyValuePair.Create<string, JsonNode?>(AtKey, at.ToUnixTimeTicks()),
                            KeyValuePair.Create(ContentKey, node),
                        ]).ToJsonString()))
                        select IO.pure(revision)),
        };

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => RemoveValue(collection, key, when);

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => KeyName.Validated(collection).Map(section => UserText.Read(model, Some(section))
            .Bind(held => IO.lift(Listed(held, prefix, limit)
                .Traverse(row => Opened(row.Key, row.Value)
                    .Map(Stored<Unit> (entry) => new Stored<Unit>.Current(row.Key, unit, entry.Revision, entry.At, entry.Content.Bytes.Length, entry.Schema)))
                .As()))
            .Map(static rows => IO.pure(rows)));

    // --- [VALUES]

    protected override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string scope, string key)
        => KeyName.Validated(scope).Map(section => UserText.Read(model, Some(section))
            .Map(held => held.Find(key).Map(static text => (EncodedBytes)new EncodedBytes.Json(Encoding.UTF8.GetBytes(text))))
            .Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Unit>>> SetValue(string scope, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => (when, expiry, value) switch {
            ( { IsSome: true }, _, _) or (_, { IsSome: true }, _) or (_, _, EncodedBytes.MsgPack or EncodedBytes.Cbor)
                => Fault.Of(DataReason.Unsupported, (path, Scope: scope, Key: key, When: when, Expiry: expiry, Content: value.GetType())),
            (_, _, EncodedBytes.Json { Bytes: var bytes }) => KeyName.Validated(scope)
                .Map(section => Written(section, key, Some(Encoding.UTF8.GetString(bytes.Span))).Map(static written => IO.pure(written))),
        };

    protected override Fin<IO<IO<bool>>> RemoveValue(string scope, string key, Option<Precondition> when)
        => Fault.Unless(when.IsNone, DataReason.Unsupported, (path, Scope: scope, Key: key, Precondition: when)).Bind(_ => KeyName.Validated(scope).Map(section =>
            from held in UserText.Read(model, Some(section))
            let present = held.ContainsKey(key)
            from removed in Prelude.when(present, Written(section, key, None)).As()
            select IO.pure(present)));

    protected override Fin<IO<IO<Seq<string>>>> ScanValues(string scope, Option<string> prefix, Option<int> limit)
        => KeyName.Validated(scope).Map(section => UserText.Read(model, Some(section))
            .Map(held => Listed(held, prefix, limit).Map(static row => row.Key))
            .Map(static keys => IO.pure(keys)));

    // --- [LIFECYCLE]

    public override async ValueTask DisposeAsync() {
        await when(_changed.Value, Archives.Write(model, path)).As().Finally(IO.lift(model.Dispose)).RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    // --- [ENTRIES]

    private IO<Unit> Written(KeyName section, string key, Option<string> text)
        => UserText.Write(model, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key, text)), Some(section))
            .Bind(_ => IO.lift(() => ignore(_changed.Swap(static _ => true))));

    private static Seq<(string Key, string Value)> Listed(HashMap<EqStringOrdinalIgnoreCase, string, string> held, Option<string> prefix, Option<int> limit)
        => limit.Fold(
            toSeq(toSeq(held).Filter(row => prefix.ForAll(start => row.Key.StartsWith(start, StringComparison.OrdinalIgnoreCase))).OrderBy(static row => row.Key, StringComparer.Ordinal)),
            static (rows, count) => rows.Take(count));

    private static byte[] Canonical(JsonNode? content) => Encoding.UTF8.GetBytes(content?.ToJsonString() ?? "null");

    private Fin<(EncodedBytes Content, Option<int> Schema, Instant At, Revision Revision)> Opened(string key, string text)
        => from envelope in Try.lift(() => Optional(JsonNode.Parse(text)?.AsObject())
                   .Bind(static root => Optional(root[AtKey]).Map(at => (
                       Content: Canonical(root[ContentKey]),
                       Schema: Optional(root[SchemaKey]).Map(static schema => schema.GetValue<int>()),
                       At: Instant.FromUnixTimeTicks(at.GetValue<long>())))))
               .Run()
               .Bind(found => found.ToFin(Error.New(text)))
               .MapFail(error => Fault.Of(DataReason.Unreadable, (path, Key: key), inner: error))
           from revision in Revision.From(ContentDigest.Compute(DigestKind.XxHash128, envelope.Content).Hex)
           select (Content: (EncodedBytes)new EncodedBytes.Json(envelope.Content), envelope.Schema, envelope.At, Revision: revision);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Archives {

    // --- [SCOPES]

    public static IO<T> Use<T>(ArchiveSource source, Func<ArchiveRead, IO<T>> body)
        => use(source.Opened, static read => IO.lift(read.Model.Dispose)).Bind(body).Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<File3dm, IO<T>> edit, Option<File3dmWriteOptions> options = default)
        => Use(path, read => edit(read.Model).Bind(value => Write(read.Model, path, options).Map(_ => value)));

    // --- [WRITES]

    public static IO<Unit> Write(File3dm model, FilePath path, Option<File3dmWriteOptions> options = default)
        => from folder in IO.lift(() => Directory.CreateDirectory(path.Folder))
           let staged = path.Folder[NamePart.Create(Guid.NewGuid().ToString("N")), ModelFormat.Extension]
           from published in IO.lift(() => model.WriteWithLog(staged, options.IfNone(static () => new File3dmWriteOptions()), out string log)
                   ? Fin.Succ(unit)
                   : Fault.Of(RhinoReason.Unwritable, path, inner: Error.New(log)))
               .Bind(_ => use(() => File.OpenHandle(staged, FileMode.Open, FileAccess.Write)).Bind(handle => IO.lift(() => RandomAccess.FlushToDisk(handle))).Bracket())
               .Bind(_ => FilePublication.Publish(staged, path))
               .Finally(IO.lift(() => File.Delete(staged)))
           select published;

    public static IO<ReadOnlyMemory<byte>> Bytes(File3dm model, Option<File3dmWriteOptions> options = default)
        => IO.lift(() => Optional(model.ToByteArray(options.IfNone(static () => new File3dmWriteOptions())))
            .Map(static bytes => (ReadOnlyMemory<byte>)bytes)
            .ToFin(Fault.Of(RhinoReason.Unwritable, typeof(File3dm))));

    public static IO<Unit> Embed(File3dm model, FilePath path) => path.Existing.Bind(_ => Products.Accepted(() => model.EmbeddedFiles.Add(path)));

    public static IO<Seq<FilePath>> Extract(File3dm model, FolderPath folder)
        => from candidates in IO.lift(() => Conversions.Rows(model.EmbeddedFiles)
               .Traverse(file => FilePath.From(Path.Join(folder.To(), Path.GetFileName(file.Filename.Replace('\\', Path.AltDirectorySeparatorChar))))
                   .Map(path => (File: file, Path: path)))
               .As())
           from rows in IO.lift(Conversions.Unique(candidates, static row => row.Path.To(), StringComparer.OrdinalIgnoreCase))
           from saved in IO.lift(() => Products.Each(rows, static (row, index) => Fault.Unless(row.File.SaveToFile(row.Path), RhinoReason.Unwritable, row.Path, index)))
           select rows.Map(static row => row.Path);

    // --- [READS]

    public static IO<Seq<ObjectFinding>> Verify(File3dm model)
        => IO.lift(() => Conversions.Rows(model.Objects).Choose(static item => item.Geometry switch {
            null => Some(new ObjectFinding(item.Id, None)),
            var geometry => geometry.IsValidWithLog(out string log) ? None : Some(new ObjectFinding(item.Id, Some(log))),
        }).Strict());

    public static IO<ArchiveAudit> Audit(File3dm model, bool repair = false)
        => IO.lift(() => new ArchiveAudit(model.Audit(repair, out int repaired, out string errors, out int[] warnings) is 0, repaired, errors, toSeq(warnings)));

    public static IO<Transform> Scaling(File3dm model, RhinoDoc doc)
        => IO.lift(() => Conversions.Present(LengthUnit.Scale(model.Settings.ModelUnits, doc.ModelUnits))
            .Filter(static scale => scale > 0d)
            .ToFin(Fault.Of(RhinoReason.Missing, (From: model.Settings.ModelUnits, To: doc.ModelUnits)))
            .Map(static scale => Transform.Scale(Point3d.Origin, scale)));
}
