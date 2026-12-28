using System.Text.Json;
using MathNet.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rhino;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

[ValueObject<string>(SkipIParsable = true)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinal, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PresetName {
    [MethodShape]
    public static Fin<PresetName> Validated(string value) => TryCreate(value, out PresetName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = value.Trim() switch {
            { Length: > 0 } trimmed => (default(Fault<RhinoReason>?), trimmed),
            _ => (Fault.Of(RhinoReason.Unqualified, value), value),
        };
}

public sealed record DocumentDictionary(Func<RhinoDoc, DictionaryOwner> Open, Func<ArchiveHeader, DictionaryOwner> Saved, Func<RhinoDoc, HostEvent<Unit>> Changed);

public closed record PresetLocation<T> where T : notnull {
    public sealed record Stock(Seq<Preset<T>> Presets) : PresetLocation<T>;

    public sealed record Document(DocumentDictionary Storage) : PresetLocation<T>;

    public sealed record User : PresetLocation<T>;

    public sealed record Shared(FolderPath Folder) : PresetLocation<T>;

    internal bool InFolder => this is User or Shared;
}

public sealed record Preset<T>(Guid Id, PresetName Name, Fin<T> Value) where T : notnull {
    public Option<PresetLocation<T>> Location { get; init; }

    internal Option<PresetOrigin<T>> Origin { get; init; }

    internal Option<(string Key, Revision Revision)> File => Origin.Bind(static origin => origin.File);
}

internal sealed record PresetOrigin<T>(PresetLocation<T> Location, Option<PresetRecord> Record, Option<(string Key, Revision Revision)> File) where T : notnull;

internal sealed record PresetRecord(Guid Id, string Name, JsonElement Value) {
    public bool Equals(PresetRecord? other)
        => other is not null && Id == other.Id && string.Equals(Name, other.Name, StringComparison.Ordinal) && JsonElement.DeepEquals(Value, other.Value);

    public override int GetHashCode() => HashCode.Combine(Id, StringComparer.Ordinal.GetHashCode(Name));

    internal bool Rivals(Guid id, string name) => Id != id && string.Equals(Name, name, StringComparison.Ordinal);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Preset {
    public static Option<Preset<T>> Stepped<T>(Seq<Preset<T>> listed, Option<Guid> current, int steps) where T : notnull {
        int at = current.Bind(id => toSeq(listed.Index()).Find(row => row.Item.Id == id)).Map(static row => row.Index).IfNone(steps > 0 ? -1 : 0);
        return listed.At((int)Euclid.Modulus((long)at + steps, int.Max(listed.Count, 1)));
    }
}
