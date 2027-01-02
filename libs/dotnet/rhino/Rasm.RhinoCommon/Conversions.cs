using System.Collections;
using System.Collections.Generic;
using System.Drawing;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rhino;

namespace Rasm.RhinoCommon;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDefined<out TDefinition> {
    public static abstract TDefinition Definition { get; }
}

public enum HostSetting {
    Kept,
    Enabled,
    Disabled,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Conversions {

    // --- [SENTINELS]

    public static Guid Unset(Option<Guid> id) => id.IfNone(Guid.Empty);
    public static int Unset(Option<int> index) => index.IfNone(-1);
    public static uint Unset(Option<uint> serial) => serial.IfNone(0u);
    public static string Unset(Option<string> text) => text.IfNone("");
    public static double Unset(Option<double> scalar) => scalar.IfNone(RhinoMath.UnsetValue);
    public static Interval Unset(Option<Interval> domain) => domain.IfNone(Interval.Unset);
    public static Point3d Unset(Option<Point3d> point) => point.IfNone(Point3d.Unset);
    public static Vector3d Unset(Option<Vector3d> vector) => vector.IfNone(Vector3d.Unset);
    public static ComponentIndex Unset(Option<ComponentIndex> index) => index.IfNone(ComponentIndex.Unset);
    public static Color Unset(Option<Color> color) => color.IfNone(Color.Empty);
    public static Transform Unset(Option<Transform> transform) => transform.IfNone(Transform.Unset);

    public static Option<T> Present<T>(bool present, T value) => present ? Some(value) : None;
    public static Option<Guid> Present(Guid id) => Present(id != Guid.Empty, id);
    public static Option<int> Present(int index) => Present(index >= 0, index);
    public static Option<uint> Present(uint serial) => Present(serial is not 0u, serial);
    public static Option<string> Present(string? text) => Optional(text).Filter(static value => value.Length > 0);
    public static Option<double> Present(double scalar) => Present(RhinoMath.IsValidDouble(scalar), scalar);
    public static Option<Point3d> Present(Point3d point) => Present(point.IsValid, point);
    public static Option<Vector3d> Present(Vector3d vector) => Present(vector.IsValid, vector);
    public static Option<Plane> Present(Plane plane) => Present(plane.IsValid, plane);
    public static Option<Line> Present(Line line) => Present(line.IsValid, line);
    public static Option<BoundingBox> Present(BoundingBox box) => Present(box.IsValid, box);
    public static Option<ComponentIndex> Present(ComponentIndex index) => Present(!index.IsUnset(), index);
    public static Option<Color> Present(Color color) => Present(!color.IsEmpty && color.ToArgb() != Color.Transparent.ToArgb(), color);

    public static Option<uint> Serial(RhinoDoc? document) => Optional(document).Bind(static value => Present(value.RuntimeSerialNumber));
    internal static Option<RhinoDoc> Document(uint serial) => Present(serial).Bind(static id => Optional(RhinoDoc.FromRuntimeSerialNumber(id)));

    // --- [SEQUENCES]

    public static Seq<T> Rows<T>(IEnumerable<T?>? rows) => rows is null ? [] : LanguageExt.Seq.createRange(rows).Choose(static row => Optional(row)).Strict();

    public static Fin<Seq<TRow>> Unique<TRow, TKey>(Seq<TRow> rows, Func<TRow, TKey> key, IEqualityComparer<TKey>? comparer = null)
        where TKey : notnull
        => toSeq(rows.CountBy(key, comparer)).Filter(static counted => counted.Value > 1).Strict() switch {
            { IsEmpty: true } => rows,
            var duplicates => Error.Many(duplicates.Map<Error>(static counted => Fault.Of(RhinoReason.Repeated, counted.Key))),
        };

    // --- [TIME]

    public static Option<NodaTime.LocalDateTime> Present(DateTime value) => Present(value != DateTime.MinValue, value).Map(NodaTime.LocalDateTime.FromDateTime);
    public static Option<NodaTime.LocalDateTime> Present(DateTime? value) => Optional(value).Bind(Present);

    public static Fin<int> Whole(NodaTime.Duration span, NodaTime.Duration step)
        => step > NodaTime.Duration.Zero
            && Int128.DivRem(span.ToInt128Nanoseconds(), step.ToInt128Nanoseconds()) is var (count, remainder) && remainder == 0 && count >= 0 && count <= int.MaxValue
            ? (int)count
            : Fault.Of(RhinoReason.OutOfRange, (span, step));

    // --- [BOUNDS]

    public static Fin<Unit> Within(int index, int itemCount) => Fault.Unless(index >= 0 && index < itemCount, RhinoReason.OutOfRange, itemCount, index);
    public static Fin<double> Within(Interval domain, double parameter) => domain.IncludesParameter(parameter) ? parameter : Fault.Of(RhinoReason.OutOfRange, (domain, parameter));

    // --- [GEOMETRY]

    public static Fin<Quaternion> Turn(Transform rotation)
        => rotation.IsRotation
            ? Quaternion.Rotation(Plane.WorldXY, new Plane(Point3d.Origin, rotation * Vector3d.XAxis, rotation * Vector3d.YAxis))
            : Fault.Of(RhinoReason.Invalid, rotation);

    internal static double SignedVolume(Mesh mesh) {
        using VolumeMassProperties? mass = mesh.IsManifold(topologicalTest: true, out bool oriented, out bool boundary) && oriented && !boundary
            ? VolumeMassProperties.Compute(mesh, volume: true, firstMoments: false, secondMoments: false, productMoments: false)
            : null;
        return mass?.Volume ?? 0d;
    }

    internal static void Flip(Mesh mesh) {
        using (mesh.GetUnsafeLock(writable: true)) mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true, ngonsBoundaryDirection: true);
    }

    // --- [DECODING]

    public static Fin<T> Cast<T>(object? value, object? subject = null) where T : notnull
        => value is T typed ? typed : Fault.Of(RhinoReason.Mismatched, subject is null ? (value?.GetType(), typeof(T)) : (subject, value?.GetType(), typeof(T)));

    public static Fin<T> Known<T>(T value) where T : struct, Enum => Enum.IsDefined(value) ? value : Fault.Of(RhinoReason.Unsupported, value);

    extension(HostSetting setting) {
        public Fin<T> Apply<T>(T kept, Func<bool, T> set)
            => Known(setting).Map(known => known switch {
                HostSetting.Kept => kept,
                HostSetting.Enabled => set(true),
                HostSetting.Disabled => set(false),
            });
    }

    public static Fin<Guid> Identified(ICustomAttributeProvider owner)
        => owner.GetCustomAttributes(typeof(GuidAttribute), inherit: false) switch {
            [GuidAttribute declared] => parseGuid(declared.Value).ToFin(Fault.Of(RhinoReason.Invalid, owner)),
            _ => Fault.Of(RhinoReason.Missing, (typeof(GuidAttribute), owner)),
        };

    // --- [REQUIREMENTS]

    public static Fin<T> Required<T>(
        T? value, Option<int> index = default, object? subject = null, [CallerArgumentExpression(nameof(value))] string expression = "") where T : class
        => Required(Optional(value), index, subject, expression);

    public static Fin<T> Required<T>(
        T? value, Option<int> index = default, object? subject = null, [CallerArgumentExpression(nameof(value))] string expression = "") where T : struct
        => Required(Optional(value), index, subject, expression);

    public static Fin<T> Required<T>(Option<T> value, Option<int> index = default, object? subject = null, [CallerArgumentExpression(nameof(value))] string expression = "")
        => value.Match<Fin<T>>(static held => held, () => Fault.Of(RhinoReason.Missing, subject ?? new HostCall(expression), index));

    public static Fin<Unit> Unreported(string? report, [CallerArgumentExpression(nameof(report))] string expression = "")
        => string.IsNullOrEmpty(report) ? unit : Fault.Of(RhinoReason.Declined, new HostCall(expression), inner: Error.New(report));

    public static bool Same<T>(T held, T wanted)
        => (held, wanted) switch {
            (Color left, Color right) => Present(left).Map(static color => color.ToArgb()) == Present(right).Map(static color => color.ToArgb()),
            (Rhino.DocObjects.Font left, Rhino.DocObjects.Font right) => Face(left) == Face(right),
            (Array left, Array right) => StructuralComparisons.StructuralEqualityComparer.Equals(left, right),
            (null, string { Length: 0 }) or (string { Length: 0 }, null) => true,
            _ => EqualityComparer<T>.Default.Equals(held, wanted),
        };

    public static (string, string, string, Rhino.DocObjects.Font.FontWeight, Rhino.DocObjects.Font.FontStyle, Rhino.DocObjects.Font.FontStretch, bool, bool, double) Face(Rhino.DocObjects.Font font)
        => (font.FamilyName, font.PostScriptName, font.RichTextFontName, font.Weight, font.Style, font.Stretch, font.Underlined, font.Strikeout, font.PointSize);
}
