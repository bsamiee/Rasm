using System.Collections;
using System.Collections.Concurrent;
using System.Collections.Specialized;
using System.Drawing;
using System.Globalization;
using System.IO.Hashing;
using System.Reflection;
using System.Runtime.CompilerServices;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class ComponentContent {
    private static readonly ConcurrentDictionary<Type, Seq<PropertyInfo>> s_settings = new();

    private static Seq<(string Key, string? Value)> UserStrings(int count, Func<NameValueCollection?> read)
        => count is 0 || read() is not { Count: > 0 } strings
            ? []
            : toSeq(strings.AllKeys.OfType<string>().Order(StringComparer.Ordinal).Select(key => (key, strings.Get(key)))).Strict();

    // --- [VALUES]

    public static Seq<(ComponentIndex Face, int Channel)> FaceChannels(GeometryBase shape)
        => shape switch {
            Brep brep => toSeq(brep.Faces).Choose(static face => face.MaterialChannelIndex is > 0 and var channel ? Some((face.ComponentIndex(), channel)) : None).Strict(),
            SubD subd => toSeq(subd.Faces).Choose(static face => face.MaterialChannelIndex is > 0 and var channel ? Some((face.ComponentIndex(), channel)) : None).Strict(),
            _ => [],
        };

    internal static Seq<PropertyInfo> Settings(Type owner)
        => s_settings.GetOrAdd(owner, static type => toSeq(type.GetProperties(BindingFlags.Public | BindingFlags.Instance)
            .Where(property => property is { GetMethod.IsPublic: true, SetMethod.IsPublic: true } && !property.IsDefined(typeof(ObsoleteAttribute), inherit: false)
                && (property.PropertyType.IsValueType || property.PropertyType == typeof(string) || property.PropertyType == typeof(Rhino.DocObjects.Font))
                && (property.Name is nameof(ModelComponent.Name) || !type.IsSubclassOf(typeof(ModelComponent)) || typeof(ModelComponent).GetProperty(property.Name) is null))
            .OrderBy(static property => property.Name, StringComparer.Ordinal)).Strict());

    private static string Content(ObjectAttributes row) => RhinoArchive.Serialized(row, new SerializationOptions { WriteUserData = true }).ThrowIfFail();

    internal static Seq<(Guid TypeId, int DictCount, uint DictSerial, Transform Xform)> UserData(CommonObject owner)
        => !owner.HasUserData
            ? []
            : toSeq(owner.UserData.Where(static entry => entry?.ShouldWrite is true)
                .Select(static entry => entry is UserDictionary { Dictionary: var dictionary }
                    ? (TypeId: entry.GetType().GUID, DictCount: dictionary.Count, DictSerial: dictionary.ChangeSerialNumber, Xform: entry.Transform)
                    : (TypeId: entry.GetType().GUID, DictCount: -1, DictSerial: 0u, Xform: entry.Transform))
                .OrderBy(static row => row.TypeId)).Strict();

    // --- [COMPARISON]

    internal static bool SameGeometry(GeometryBase left, GeometryBase right)
        => GeometryBase.GeometryEquals(left, right) && FaceChannels(left) == FaceChannels(right);

    internal static uint GeometryCrc(GeometryBase shape)
        => FaceChannels(shape).Fold(shape.DataCRC(0u), static (crc, row) => RhinoMath.CRC32(RhinoMath.CRC32(crc, row.Face.Index), row.Channel));

    internal static bool Same<T>(T live, T staged) where T : CommonObject
        => ReferenceEquals(live, staged) || (live, staged) switch {
            (ObjectAttributes left, ObjectAttributes right) => Digest(left).Bind(held => Digest(right).Map(other => held == other))
                .IfNone(() => string.Equals(Content(left), Content(right), StringComparison.Ordinal)),
            (GeometryBase left, GeometryBase right) => left.GetType() == right.GetType()
                && SameGeometry(left, right)
                && ((left, right) is not (ClippingPlaneSurface clip, ClippingPlaneSurface other) || (ClipParticipation.Of(clip) == ClipParticipation.Of(other)
                    && clip.Depth == other.Depth && toHashSet(clip.ViewportIds()) == toHashSet(other.ViewportIds())))
                && UserStrings(left.UserStringCount, left.GetUserStrings) == UserStrings(right.UserStringCount, right.GetUserStrings)
                && UserData(left) == UserData(right),
            _ => false,
        };

    internal static Option<UInt128> Digest(CommonObject owner)
        => Native.Available && owner is ObjectAttributes or DimensionStyle or HatchPattern or Linetype or SectionStyle
            ? Native.Value<rhino_sha1>(owner.GetType(), hash => NativeMethods.rhino_component_hash_read((ON_Object*)Native.ConstPointer(owner), hash), owner)
                .Map(hash => ContentKeys.Of(owner.GetType().Name, new ReadOnlySpan<byte>(&hash, sizeof(rhino_sha1)))).ToOption()
            : None;

    internal static UInt128 Hash(CommonObject owner)
        => Digest(owner).IfNone(() => ContentKeys.Of(owner.GetType().Name, hash => Appended(hash, owner switch {
            ObjectAttributes row => Content(row),
            DimensionStyle row => DimensionStyles.Table.Content(row),
            HatchPattern row => HatchPatterns.Table.Content(row),
            Linetype row => Linetypes.Table.Content(row),
            SectionStyle row => SectionStyles.Table.Content(row),
            GeometryBase shape => (shape.ObjectType, GeometryCrc(shape), UserStrings(shape.UserStringCount, shape.GetUserStrings), UserData(shape)),
            ModelComponent row => (row.Id, row.Name, row.DataCRC(0u), UserData(row)),
            _ => (owner.GetHashCode(), UserData(owner)),
        })));

    private static XxHash128 Appended(XxHash128 hash, object? value)
        => value switch {
            null => hash.Integer(0),
            string text => hash.Integer(1).Text(text),
            double number => hash.Number(number),
            Guid id => hash.Id(id),
            UInt128 digest => hash.Integer(digest),
            Color color => hash.Integer(color.ToArgb()),
            Rhino.DocObjects.Font font => Appended(hash, Conversions.Face(font)),
            Point2d at => hash.Number(at.X).Number(at.Y),
            Vector2d along => hash.Number(along.X).Number(along.Y),
            Plane frame => Appended(hash, (frame.OriginX, frame.OriginY, frame.OriginZ, frame.XAxis.X, frame.XAxis.Y, frame.XAxis.Z, frame.YAxis.X, frame.YAxis.Y, frame.YAxis.Z)),
            Transform placement => Appended(hash, placement.ToDoubleArray(rowDominant: true)),
            HashMap<EqStringOrdinalIgnoreCase, string, string> texts => Appended(hash, texts.ToSeq().OrderBy(static row => row.Key, StringComparer.Ordinal)),
            ITuple row => Enumerable.Range(0, row.Length).Aggregate(hash, (held, at) => Appended(held, row[at])),
            IEnumerable rows => hash.Rows(toSeq(rows.Cast<object?>()).Strict(), Appended),
            _ => hash.Integer(Convert.ToInt64(value, CultureInfo.InvariantCulture)),
        };
}
