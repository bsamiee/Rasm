using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using IniParser.Model;
using IniParser.Model.Configuration;
using IniParser.Parser;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ModeKey(Option<string> Section, string Entry) {
    internal static ModeKey Name { get; } = new(None, nameof(Name));
    internal static ModeKey Order { get; } = new(None, nameof(Order));
    internal static ModeKey DerivedFrom { get; } = new(None, nameof(DerivedFrom));
    internal static ModeKey AddToMenu { get; } = new(None, nameof(AddToMenu));
    internal static ModeKey PipelineId { get; } = new(None, nameof(PipelineId));
    internal static ModeKey AllowObjectAssignment { get; } = new(None, nameof(AllowObjectAssignment));
    internal static ModeKey SupportsShadeCommand { get; } = new(None, "SupportsShadeCmd");

    internal bool IsRegistration => this == Name || this == Order || this == DerivedFrom || this == AddToMenu;
}

public readonly union ModeValue(bool, int, float, Color, Guid, Vector3d, string, ModeValue.Bits, ModeValue.Packaged) {
    public sealed record Bits(int Set, int Mask);

    public sealed record Packaged(string Path);

    private const string Yes = "y";
    private const string No = "n";
    private const string NoColor = "-1";

    internal Fin<string> Formatted(Option<FolderPath> package)
        => this switch {
            bool flag => flag ? Yes : No,
            int whole => whole.ToString(CultureInfo.InvariantCulture),
            Bits bits => bits.Set.ToString(CultureInfo.InvariantCulture),
            float real when float.IsFinite(real) => real.ToString(CultureInfo.InvariantCulture),
            Color { IsEmpty: true } => NoColor,
            Color color => $"{color.R},{color.G},{color.B}",
            Guid id => id.ToString("D"),
            Vector3d { IsValid: true } vector => string.Create(CultureInfo.InvariantCulture, $"{vector.X},{vector.Y},{vector.Z}"),
            float or Vector3d => Fault.Of(RhinoReason.Invalid, this),
            string text => text,
            Packaged asset => package.Match(
                Some: folder => Try.lift(() => Path.GetFullPath(asset.Path, folder.To())).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Invalid, asset.Path, inner: error))
                    .Bind(FilePath.From)
                    .Bind(file => {
                        string relative = Path.GetRelativePath(folder.To(), file.To());
                        return Fault.Unless(!Path.IsPathRooted(relative) && !relative.StartsWith($"..{Path.DirectorySeparatorChar}", StringComparison.Ordinal)
                            && relative is not "..", RhinoReason.OutOfRange, asset.Path).Map(_ => file);
                    }),
                None: () => FilePath.From(asset.Path))
                .Bind(file => Fault.Unless(File.Exists(file.To()), RhinoReason.Missing, file).Map(_ => file.To())),
        };

    internal bool Holds(string host, string formatted)
        => this switch {
            bool => string.Equals(host, formatted, StringComparison.OrdinalIgnoreCase),
            int whole => Number<int>(host) == Some(whole),
            Bits bits => Number<int>(host).Exists(held => (held & bits.Mask) == bits.Set),
            float real => Number<float>(host) == Some(real),
            Color { IsEmpty: true } => host is NoColor,
            Color color => ReadColor(host) == Some(Color.FromArgb(color.R, color.G, color.B)),
            Guid id => parseGuid(host) == Some(id),
            Vector3d vector => Triple<double, Vector3d>(host, static (x, y, z) => new Vector3d(x, y, z))
                .Exists(held => held.EpsilonEquals(vector, Rhino.RhinoMath.ZeroTolerance)),
            string or Packaged => string.Equals(host, formatted, StringComparison.Ordinal),
        };

    internal ModeValue Over(Option<ModeValue> earlier)
        => this is Bits later
            ? earlier.Map<ModeValue>(held => held switch {
                Bits prior => (ModeValue)new Bits((prior.Set & ~later.Mask) | later.Set, prior.Mask | later.Mask),
                int whole => (ModeValue)((whole & ~later.Mask) | later.Set),
                _ => later,
            }).IfNone(this)
            : this;

    internal static HashMap<ModeKey, ModeValue> Overlaid(HashMap<ModeKey, ModeValue> earlier, HashMap<ModeKey, ModeValue> later)
        => later.AsIterable().Fold(earlier, static (rows, row) => rows.AddOrUpdate(row.Key, row.Value.Over(rows.Find(row.Key))));

    internal static Option<bool> ReadFlag(string text) => text switch { Yes => Some(value: true), No => Some(value: false), _ => None };

    internal static Option<T> Choice<T>(string text) where T : struct, Enum
        => Number<int>(text).Filter(static value => Enum.IsDefined(typeof(T), value)).Map(static value => (T)Enum.ToObject(typeof(T), value));

    internal static Option<T> Number<T>(string text) where T : struct, INumber<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T value) && T.IsFinite(value) ? value : None;

    internal static Option<Color> ReadColor(string text)
        => text is NoColor ? Some(Color.Empty) : Triple<byte, Color>(text, static (r, g, b) => Color.FromArgb(r, g, b));

    private static Option<TResult> Triple<T, TResult>(string text, Func<T, T, T, TResult> make) where T : struct, INumber<T>
        => text.Split(',') is [var first, var second, var third]
            ? from x in Number<T>(first) from y in Number<T>(second) from z in Number<T>(third) select make(x, y, z)
            : None;
}

public sealed partial record ModeTable(HashMap<ModeKey, string> Rows) {
    private static readonly IniParserConfiguration s_configuration = new() {
        AllowDuplicateKeys = true,
        AllowDuplicateSections = true,
        OverrideDuplicateKeys = true,
        AssigmentSpacer = "",
        NewLineStr = "\r\n",
        SectionRegex = Sections,
        CommentRegex = EmptyTextures,
    };

    [GeneratedRegex(@"^\[.*\]$", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex Sections { get; }

    [GeneratedRegex("^=$", RegexOptions.None, matchTimeoutMilliseconds: 1000)]
    private static partial Regex EmptyTextures { get; }

    // --- [TEXT]

    internal static (Option<Guid> Mode, ModeTable Rows) Parse(string text) {
        IniData data = new IniDataParser(s_configuration).Parse(text);
        return (
            toSeq(data.Sections).Choose(static section => section.SectionName.Split('\\', 3) is [_, var id, ..] ? parseGuid(id) : None).Head,
            new(HashMap<ModeKey, string>().AddOrUpdateRange(
                data.Global.Select(static row => (new ModeKey(None, row.KeyName), row.Value))
                    .Concat(from section in data.Sections
                            let relative = section.SectionName.Split('\\', 3) is [_, _, var name] ? Some(name) : Option<string>.None
                            from row in section.Keys
                            select (new ModeKey(relative, row.KeyName), row.Value)))));
    }

    internal string Rendered(Guid id) {
        IniData data = new() { Configuration = s_configuration };
        string root = $"DisplayMode\\{id:D}";
        toSeq(Ordered).Iter(row => data[row.Section is null ? root : $"{root}\\{row.Section}"][row.Name] = row.Value);
        return data.ToString();
    }

    // --- [RECORDS]

    internal ModeRow[] Ordered
        => [.. toSeq<(ModeKey Key, string Value)>(Rows)
            .OrderBy(static row => row.Key.Section.ValueUnsafe(), StringComparer.Ordinal)
            .ThenBy(static row => row.Key.Entry, StringComparer.Ordinal)
            .Select(static row => new ModeRow(row.Key.Section.ValueUnsafe(), row.Key.Entry, row.Value))];

    internal static ModeTable Of(IEnumerable<ModeRow> rows)
        => new(toHashMap(rows.Select(static row => (new ModeKey(Optional(row.Section), row.Name), row.Value))));

    // --- [MERGES]

    internal static ModeTable Unconfigured { get; } = new(HashMap<ModeKey, string>());

    internal ModeTable With(ModeTable over) => new(Rows.AddOrUpdateRange(over.Rows.AsIterable()));

    internal ModeTable Named(string name) => new(Rows.AddOrUpdate(ModeKey.Name, name));

    internal ModeTable Unregistered => new(Rows.Filter(static (key, _) => !key.IsRegistration));

    internal ModeTable Registered => new(Rows.Filter(static (key, _) => key.IsRegistration));

    internal ModeTable Owned => new(Rows.Filter(static (key, _) => key != ModeKey.Order && key != ModeKey.DerivedFrom));

    internal ModeTable Rebasing(ModeTable previous, ModeTable next)
        => new ModeTable(next.Rows.Filter((key, _) => Rows.ContainsKey(key) || !previous.Rows.ContainsKey(key)))
            .With(new ModeTable(Rows.Filter((key, value) => previous.Rows.Find(key) != Some(value))));
}

internal sealed record ModeProfile(Seq<ModeRow> Rows, Option<ViewportStyle> Native = default) {
    internal ModeTable Table => ModeTable.Of(Rows);
}

internal sealed record ModePatch(ModeTable Table, HashMap<ModeKey, ModeValue> Keys) {
    internal static ModePatch Empty { get; } = new(ModeTable.Unconfigured, []);

    internal ModePatch With(ModePatch later)
        => new(Table.With(later.Table), Keys.AddOrUpdateRange(later.Keys.AsIterable()));

    internal ModePatch WithoutRegistration
        => new(Table.Unregistered, Keys.Filter(static (key, _) => !key.IsRegistration));

    public static Fin<ModePatch> Of(HashMap<ModeKey, ModeValue> keys, Option<ModeTable> current = default, Option<FolderPath> package = default) {
        HashMap<ModeKey, ModeValue> stated = keys.Map((key, value) => value.Over((ModeValue)
            current.Bind(held => held.Rows.Find(key)).Bind(ModeValue.Number<int>).IfNone(0)));
        return toSeq<(ModeKey Key, ModeValue Value)>(stated).Traverse(row => row.Value.Formatted(package).Map(text => (row.Key, text))).As()
            .Map(rows => new ModePatch(new ModeTable(toHashMap(rows)), stated));
    }

    public ModePatch Applying(ModeTable current, ModeTable target)
        => new(target, Keys.Filter((key, _) => target.Rows.Find(key) != current.Rows.Find(key))
            .AddOrUpdateRange(Seq(ModeKey.PipelineId, ModeKey.DerivedFrom).Choose(key =>
                Conversions.Present(target.Rows.Find(key) != current.Rows.Find(key), key)
                    .Bind(held => target.Rows.Find(held).Bind(parseGuid).Map(id => (held, (ModeValue)id))))));

    public Fin<Unit> Verify(Guid id, ModeTable live)
        => toSeq(Keys.Filter((key, value) => !Table.Rows.Find(key).Exists(text => live.Rows.Find(key).Exists(held => value.Holds(held, text)))).Keys).Strict() switch {
            { IsEmpty: true } => unit,
            var rejected => Fault.Of(RhinoReason.Declined, (id, Keys: rejected)),
        };
}

internal readonly record struct ModeRow(string? Section, string Name, string Value) {
    internal int Length => checked((Section?.Length ?? 0) + Name.Length + Value.Length);

    internal unsafe rhino_mode_row Encode(ushort* units) {
        int section = Section?.Length ?? 0;
        Section.AsSpan().CopyTo(new Span<char>(units, section));
        Name.AsSpan().CopyTo(new Span<char>(units + section, Name.Length));
        Value.AsSpan().CopyTo(new Span<char>(units + section + Name.Length, Value.Length));
        return new() {
            section = new() { units = units, count = (nuint)section },
            key = new() { units = units + section, count = (nuint)Name.Length },
            value = new() { units = units + section + Name.Length, count = (nuint)Value.Length },
        };
    }
}
