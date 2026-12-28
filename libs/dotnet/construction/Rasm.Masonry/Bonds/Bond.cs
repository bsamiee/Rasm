using System.Text.Json;

namespace Rasm.Masonry.Bonds;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CourseAxis {
    Up,
    Along,
    Through,
}

public enum Laying {
    Repeated,
    First,
    Last,
}

public readonly record struct BrickSpan(double Lengths, double Heights) {
    public double Over((double Length, double Height) pitch) => Lengths * pitch.Length + Heights * pitch.Height;
}

public readonly record struct JointWidth(double Width, double Least, double Most) {
    public JointWidth(double width) : this(width, width, width) { }
}

public sealed record DivisionUnit(BrickSpan Span, UnitKind Kind) {
    public Option<Division> Inside { get; init; }
    public int Count { get; init; } = 1;
    public Laying Laid { get; init; }
    public int Quarters { get; init; }
}

public sealed record Division(CourseAxis Axis, Seq<DivisionUnit> Units) {
    public Option<string> Joint { get; init; }
    public BrickSpan Shift { get; init; }
    public BrickSpan Advance { get; init; }

    public Seq<Division> Nested => this.Cons(Units.Bind(static unit => unit.Inside.ToSeq()).Bind(static inside => inside.Nested));
}

public sealed record Bond(Division Wall) {
    public HashMap<string, JointWidth> Joints { get; init; }

    // --- [READING]

    public static Fin<Bond> Read(JsonElement source)
        => Try.lift(() => Decoded(source)).Run().MapFail(error => Fault.Wrap(error, MasonryReason.BondUnreadable, source.ValueKind));

    private static Fin<Bond> Decoded(JsonElement source) {
        Seq<JsonElement> divisions = Rows(source, "divisions");
        HashMap<string, UnitKind> kinds = toHashMap(Rows(source, "kinds").Map(static row => (Name(row), new UnitKind(Name(row), Number(row, "projection")))));
        return from first in divisions.Head.ToFin(Fault.Of(MasonryReason.BondUnreadable, source.ValueKind))
               from wall in Divided(first, [])
               select new Bond(wall) {
                   Joints = toHashMap(Rows(source, "joints").Map(static row => {
                       double width = Number(row, "width");
                       return (Name(row), new JointWidth(width, Number(row, "least", width), Number(row, "most", width)));
                   })),
               };

        Fin<Division> Divided(JsonElement row, HashSet<string> around)
            => from units in Rows(row, "units").Traverse(unit => Unit(unit, around.TryAdd(Name(row)))).As()
               select new Division(Named<CourseAxis>(row, "axis"), units.Strict()) {
                   Joint = Text(row, "joint"), Shift = Span(row, "shift"), Advance = Span(row, "advance"),
               };

        Fin<DivisionUnit> Unit(JsonElement row, HashSet<string> around)
            => from inside in Text(row, "inside").Traverse(name => divisions.Find(division => string.Equals(Name(division), name, StringComparison.Ordinal) && !around.Contains(name))
                   .ToFin(Fault.Of(MasonryReason.BondUnstated, name)).Bind(division => Divided(division, around))).As()
               let kind = Text(row, "kind").IfNone("")
               select new DivisionUnit(Span(row, "span"), kinds.Find(kind).IfNone(() => new UnitKind(kind))) {
                   Inside = inside, Count = int.Max(1, (int)Number(row, "count")), Laid = Named<Laying>(row, "laid"), Quarters = (int)Number(row, "quarters"),
               };
    }

    private static Option<JsonElement> Member(JsonElement row, string name) => row.TryGetProperty(name, out JsonElement held) ? Some(held) : None;

    private static Seq<JsonElement> Rows(JsonElement row, string name) => Member(row, name).ToSeq().Bind(static held => toSeq(held.EnumerateArray())).Strict();

    private static Option<string> Text(JsonElement row, string name) => Member(row, name).Bind(static held => Optional(held.GetString()));

    private static string Name(JsonElement row) => Text(row, "name").IfNone("");

    private static double Number(JsonElement row, string name, double otherwise = 0d) => Member(row, name).Map(static held => held.GetDouble()).IfNone(otherwise);

    private static BrickSpan Span(JsonElement row, string name) => Member(row, name).Map(static held => new BrickSpan(held[0].GetDouble(), held[1].GetDouble())).IfNone(default(BrickSpan));

    private static T Named<T>(JsonElement row, string name) where T : struct, Enum => Text(row, name).Map(static held => Enum.Parse<T>(held, ignoreCase: true)).IfNone(default(T));
}
