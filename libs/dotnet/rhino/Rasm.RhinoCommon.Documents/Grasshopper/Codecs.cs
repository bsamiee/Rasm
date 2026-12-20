using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Grasshopper;

// --- [OPERATIONS] ------------------------------------------------------------------------

public static class GrasshopperCodecs {
    public static GrasshopperCodec<bool> Boolean { get; } = Json<bool>(static _ => true, RhinoReason.Invalid);

    public static GrasshopperCodec<int> Integer { get; } = Json<int>(static _ => true, RhinoReason.Invalid);

    public static GrasshopperCodec<double> Number { get; } = Json<double>(double.IsFinite, RhinoReason.OutOfRange);

    public static GrasshopperCodec<string> Text { get; } = new(Kind, ComputeJson.Serialize, static data => data is ['"', .., '"'] ? ComputeJson.Deserialize<string>(data) : data);

    public static GrasshopperCodec<Point3d> Point { get; } = Json<Point3d>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Vector3d> Vector { get; } = Json<Vector3d>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Line> Line { get; } = Json<Line>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Plane> Plane { get; } = Json<Plane>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Circle> Circle { get; } = Json<Circle>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Arc> Arc { get; } = Json<Arc>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Rectangle3d> Rectangle { get; } = Json<Rectangle3d>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Box> Box { get; } = Json<Box>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<Interval> Interval { get; } = Json<Interval>(static value => value.IsValid, RhinoReason.Invalid);

    public static GrasshopperCodec<RhinoArchive> Archive { get; } = new(static _ => typeof(CommonObject).ToString(), static archive => archive.ToJson(), RhinoArchive.FromJson);

    public static GrasshopperCodec<T> Common<T>(Option<SerializationOptions> options = default) where T : CommonObject
        => new(Kind, value => RhinoArchive.Serialized(value, options), RhinoArchive.Deserialized<T>);

    public static Fin<GrasshopperTree<GrasshopperItem>> EncodeTree<T>(GrasshopperTree<T> tree, GrasshopperCodec<T> codec) where T : notnull
        => tree.Traverse((path, index, value) => GrasshopperItem.Encode(value, codec).MapFail(error => Fault.Of(RhinoReason.Unwritable, (path, index), inner: error)));

    public static Fin<GrasshopperTree<T>> DecodeTree<T>(GrasshopperTree<GrasshopperItem> tree, GrasshopperCodec<T> codec) where T : notnull
        => tree.Traverse((path, index, item) => item.Decode(codec).MapFail(error => Fault.Of(RhinoReason.Mismatched, (path, index, item.Type, typeof(T).ToString()), inner: error)));

    private static string Kind<T>(T value) where T : notnull => value.GetType().ToString();

    private static GrasshopperCodec<T> Json<T>(Func<T, bool> valid, RhinoReason reason) where T : notnull
        => new(
            Kind,
            value => Fault.Unless(valid(value), reason, value).Bind(_ => ComputeJson.Serialize(value)),
            data => ComputeJson.Deserialize<T>(data).Bind(value => Fault.Unless(valid(value), reason, value).Map(_ => value)));
}
