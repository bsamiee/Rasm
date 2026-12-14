using MathNet.Numerics;
using Rasm.RhinoCommon.Document.Files;
using Rhino.PlugIns;
using Rhino.UI;

namespace Rasm.RhinoCommon.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipIParsable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PresetName {
    public static Fin<PresetName> Validated(string value) => TryCreate(value, out PresetName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = value.TrimOrNullify() is { } trimmed && !trimmed.AsSpan().ContainsAny(NamePart.s_reserved)
            ? (default(Fault<RhinoReason>?), trimmed)
            : (Fault.Of(RhinoReason.Unqualified, value), value);
}

public sealed record Preset(PresetName Name, Fin<ValueSet> Values) {
    public Option<FileInfo> File { get; internal init; }

    internal Fin<FileInfo> Saved => File.ToFin(Fault.Of(RhinoReason.Missing, Name));

    public static Preset Of(PresetName name, Seq<ValueSet> parts) => new(name, ValueSet.Of(parts));
}

public sealed record PresetShelf(Seq<Preset> Stock, Map<PresetName, Preset> User) {
    private static readonly System.Collections.Generic.Comparer<string> s_order = System.Collections.Generic.Comparer<string>.Create(Localization.LogicalSort);

    public Seq<Preset> Listed
        => Stock + toSeq(toSeq(User.RemoveRange(Stock.Map(static preset => preset.Name)).Values).OrderBy(static preset => (string)preset.Name, s_order));

    public Option<Preset> Find(PresetName name) => Stock.Find(preset => preset.Name == name) | User.Find(name);

    public Option<Preset> Current(ValueSet captured, HashSet<EntryKey> locks)
        => Listed.Find(preset => preset.Values.Exists(values => Matches(values, captured, locks)));

    public static ValueDiff Preview(ValueSet values, ValueSet captured, HashSet<EntryKey> locks)
        => captured.Diff(new ValueSet(values.Entries.Intersect(captured.Entries.Keys)).Over(captured, locks));

    public static bool Matches(ValueSet values, ValueSet captured, HashSet<EntryKey> locks)
        => toSeq(values.Entries.AsIterable())
            .Filter(entry => !locks.Contains(entry.Key))
            .Choose(entry => captured.Entries.Find(entry.Key).Map(held => string.Equals(held, entry.Value, StringComparison.Ordinal))) switch {
                var same => !same.IsEmpty && same.ForAll(identity),
            };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed record PresetBinding(DirectoryInfo Folder, Seq<Preset> Stock, IO<ValueSet> Shown, IO<HashSet<EntryKey>> Locked, Func<ValueSet, IO<ValueDiff>> Commit) {

    // --- [READS]

    public IO<PresetShelf> Shelf
        => from files in Files
           from saved in Products.Each(toSeq(files.AsIterable()).Map(static row => Read(row.Value).Try().Run().As().Map(values => new Preset(row.Key, values) { File = Some(row.Value) })))
           select new PresetShelf(Stock, toMap(saved.Map(static preset => (preset.Name, preset))));

    public IO<Option<Preset>> Current(PresetShelf shelf)
        => from captured in Shown
           from locks in Locked
           select shelf.Current(captured, locks);

    // --- [WRITES]

    public IO<ValueDiff> Apply(Preset preset) => IO.lift(preset.Values).Bind(Commit);

    public IO<ValueDiff> Stepped(int steps)
        => from shelf in Shelf
           from current in Current(shelf)
           let listed = shelf.Listed
           let at = current.Map(held => listed.TakeWhile(preset => preset.Name != held.Name).Count).IfNone(steps > 0 ? -1 : 0)
           from diff in listed.At(Euclid.Modulus(at + steps, Math.Max(listed.Count, 1))).Match(Some: Apply, None: static () => IO.pure(ValueDiff.Unchanged))
           select diff;

    public IO<Preset> Save(PresetName name) => Added(name, Shown);

    public IO<Preset> Replace(Preset preset)
        => from file in IO.lift(preset.Saved)
           from values in Shown
           from written in Written(file, values, overwrite: true)
           select preset with { Values = values };

    public IO<Preset> Rename(Preset preset, PresetName to)
        => from file in IO.lift(preset.Saved)
           from free in Free(to, Some(file))
           let target = Named(to)
           from moved in IO.lift(() => File.Move(file.FullName, target.FullName))
           select preset with { Name = to, File = Some(target) };

    public static IO<Unit> Delete(Preset preset) => IO.lift(preset.Saved).Bind(static file => IO.lift(file.Delete));

    public IO<Preset> Import(FileInfo source)
        => IO.lift(PresetName.Validated(Path.GetFileNameWithoutExtension(source.Name))).Bind(name => Added(name, Read(source)));

    public static IO<Unit> Export(Preset preset, FileInfo target)
        => preset.File.Match(Some: Read, None: () => IO.lift(preset.Values)).Bind(values => Written(target, values, overwrite: true));

    private IO<Preset> Added(PresetName name, IO<ValueSet> read)
        => from free in Free(name, renamed: None)
           from values in read
           let file = Named(name)
           from written in Written(file, values, overwrite: false)
           select new Preset(name, values) { File = Some(file) };

    private IO<Unit> Free(PresetName name, Option<FileInfo> renamed)
        => from files in Files
           let taken = Stock.Exists(preset => preset.Name == name)
               || files.Find(name).Exists(held => renamed.ForAll(file => !string.Equals(held.FullName, file.FullName, StringComparison.Ordinal)))
           from free in IO.lift(Fault.Unless(!taken, RhinoReason.Taken, name))
           select free;

    // --- [FILES]

    private const string Extension = ".json";

    public static DirectoryInfo SettingsFolder(PlugIn plugIn, string owner) => new(Path.Combine(plugIn.SettingsDirectory, "Presets", owner));

    private FileInfo Named(PresetName name) => new(Path.Combine(Folder.FullName, name + Extension));

    private IO<Map<PresetName, FileInfo>> Files
        => from found in IO.lift(() => toSeq(Folder.EnumerateFiles($"*{Extension}")).Strict())
            .Catch(static error => error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(Seq<FileInfo>()))
           from rows in IO.lift(Conversions.Unique(
               found.Choose(static file => PresetName.Validated(Path.GetFileNameWithoutExtension(file.Name)).ToOption().Map(name => (Name: name, File: file))).Strict(),
               static row => row.Name))
           select toMap(rows);

    private static IO<ValueSet> Read(FileInfo file)
        => FilePublication.Read(file.FullName, ValueSetContext.Default.ValueSet, static Fin<ValueSet> (values) => values)
            .Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, file.FullName))));

    private static IO<Unit> Written(FileInfo file, ValueSet values, bool overwrite)
        => IO.lift(OutputPath.Of(file.FullName)).Bind(path => FilePublication.Write(path, values, ValueSetContext.Default.ValueSet, overwrite));
}
