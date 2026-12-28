using System.Numerics;
using MaterialStudio.Library;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record UnitLayout(MaterialDesign Design, MaterialPart<material_units> Units) {
    private const double Smallest = 0.004;
    private const float Lengths = 4f;
    private const float Weight = 1f / 96f;

    private static readonly SKColor s_ink = new(0x80, 0x80, 0x80);
    private static readonly Seq<MaterialPreset> s_bonds = Presets(nameof(material_bond));
    private static readonly Seq<MaterialPreset> s_patterns = (s_bonds
        + Presets(nameof(material_cell)).Filter(static cell => !s_bonds.Exists(bond => string.Equals(bond.Name, cell.Name, StringComparison.Ordinal)))).Strict();

    private static readonly Seq<MaterialPreset<material_joint_width>> s_joints = [
        MaterialPresets.material_joint_width_perpend, MaterialPresets.material_joint_width_bed, MaterialPresets.material_joint_width_collar, MaterialPresets.material_joint_width_tight,
    ];

    private readonly MaterialRows _joints = Units.Rows(static (ref material_units units) => ref units.joints);
    private readonly MaterialPart<material_bond> _bond = Units.Part(static (ref material_units units) => ref units.bond);
    private readonly MaterialPart<material_cell> _cell = Units.Part(static (ref material_units units) => ref units.cell);

    internal static Func<MaterialDesign, Seq<UnitLayout>> Of { get; } = memo<MaterialDesign, Seq<UnitLayout>>(static design =>
        design.Parts<material_units>().Map(units => new UnitLayout(design, units)).Filter(static layout => layout.Numbers is ( > 0d, > 0d, _, _)).Strict());

    private static Seq<MaterialPreset> Presets(string record) => MaterialListing.Current.Record(record).ToSeq().Bind(static held => held.Presets).Strict();

    // --- [SIZES]

    private Option<material_division> Outer => _bond.Rows(static (ref material_bond bond) => ref bond.divisions).In<material_division>(Design).Head.Map(static outer => outer.Row);

    private Option<int> Bed
        => Outer.Bind(outer => Drawing.Match(Some: drawing => drawing.In(Design).Map(static drawn => drawn.bed), None: () => outer.joint)).Map(static joint => int.Max(0, (int)joint - 1));

    internal Field<MaterialDesign, double> Length => Sized("Length", static (ref material_units units) => ref units.size.X);

    internal Field<MaterialDesign, double> Height => Sized("Height", static (ref material_units units) => ref units.size.Y);

    internal Field<MaterialDesign, double> Beside => Jointed("Upright joint", Bed.Map(static _ => 0), static (ref material_units units) => ref units.joint.X);

    internal Field<MaterialDesign, double> Above => Jointed("Bed joint", Bed, static (ref material_units units) => ref units.joint.Y);

    internal (double Length, double Height, double Beside, double Above) Numbers {
        get {
            return (Read(Length), Read(Height), Read(Beside), Read(Above));

            double Read(Field<MaterialDesign, double> field) => field.Member.Read(Design).IfNone(0d);
        }
    }

    private Field<MaterialDesign, double> Sized(string name, MaterialMember<material_units, float> side) {
        MaterialControl<float> control = Units.Control(side);
        return Measured(name, control, Smallest, (design, length) => design.Edit(control.Set((float)length)));
    }

    private Field<MaterialDesign, double> Jointed(string name, Option<int> row, MaterialMember<material_units, float> gap)
        => row.Map(static number => $"[{number}]").Match(
            Some: entry => {
                MaterialPart<material_joint_width> joint = _joints.Row<material_joint_width>(entry);
                return Measured(name, _joints.Control(entry, static (ref material_joint_width held) => ref held.width), 0d, (design, width) =>
                    joint.In(design).ToFin(Fault.Of(RhinoReason.Missing, name)).Bind(held => joint.Property.Written(design, held with {
                        width = (float)width,
                        least = float.Min(held.least, (float)width),
                        most = float.Max(held.most, (float)width),
                    })));
            },
            None: () => {
                MaterialControl<float> control = Units.Control(gap);
                return Measured(name, control, 0d, (design, width) => design.Edit(control.Set((float)width)));
            });

    private Field<MaterialDesign, double> Measured(string name, MaterialControl<float> control, double least, Func<MaterialDesign, double, Fin<MaterialDesign>> write) {
        Option<Field<MaterialDesign>> listed = control.Field(Design);
        return Row.Of<MaterialDesign, double>(name, design => control.In(design).Map(static held => (double)held.Value), write,
            design => new Domain<double>.Measured(listed.Bind(field => field.Property.Measure(design)).IfNone(Scale.Length).Above(least)),
            Some(new Key.Named(name).Under(Units.Property.Key))) with {
            Help = listed.Bind(static field => field.Help),
        };
    }

    // --- [DRAWINGS]

    internal Option<MaterialPart<material_bond_drawing>> Drawing
        => Outer.Filter(static outer => outer.drawing > 0u).Map(outer => _bond.Rows(static (ref material_bond bond) => ref bond.drawings).Row<material_bond_drawing>($"[{outer.drawing - 1u}]"));

    internal float Proportion(material_bond_drawing drawing) {
        (double length, double height, double beside, double above) = Numbers;
        double breadth = Units.In(Design).Map(static held => (double)held.breadth).Filter(static depth => depth > 0d).IfNone((length - beside) / 2d);
        Vector3 unit = new((float)length, (float)height, (float)breadth);
        return (Vector3.Dot(drawing.across, unit) + (float)beside) / (Vector3.Dot(drawing.rise, unit) + (float)above);
    }

    // --- [BONDS]

    internal Seq<Field<MaterialDesign, double>> Sizes => [Length, Height, Beside, Above];

    internal Field<MaterialDesign, MaterialPreset> Pattern {
        get {
            (double Length, double Height, double Beside, double Above) numbers = Numbers;
            return (Row.Of<MaterialDesign, MaterialPreset>("Pattern",
                design => (new UnitLayout(design, Units).Bed.IsSome ? _bond.Base(design) : _cell.Base(design))
                    .Bind(static name => s_patterns.Find(held => string.Equals(held.Name, name, StringComparison.Ordinal))),
                (design, pattern) => new UnitLayout(design, Units).Laid(pattern), static _ => new Domain<MaterialPreset>.Offered(s_patterns),
                Some(new Key.Named(nameof(MaterialPreset)).Under(Units.Property.Key))) with {
                Face = (_, pattern) => new Item<MaterialPreset>(pattern.Title) { Section = s_bonds.Exists(bond => bond == pattern) ? "Bonds" : "Patterns", Terms = pattern.Synonyms }
                    .Styled(picture: Some<ItemPicture>(new ItemPicture.Live((pattern.Name, numbers), size => Drawn(pattern, size)))),
                Help = "Each is drawn at the size and joints of this material. Rest on one to see it on the wall. A new bond lets go of kept bricks.",
            }).Styled(arrangement: Some<Arrangement>(MaterialGallery.Tiles));
        }
    }

    private Fin<MaterialDesign> Laid(MaterialPreset pattern) {
        (_, _, double beside, double above) = Numbers;
        return from laid in Design.Edit(s_bonds.Exists(bond => bond == pattern)
                   ? (_joints.In<material_joint_width>(Design).IsEmpty ? s_joints : []).Fold(MaterialEdit.Empty, (held, joint) => held + _joints.Add(joint.Name, joint))
                       + _bond.Set(new MaterialPreset<material_bond>(pattern.Name))
                   : _bond.Set(default(material_bond)) + _cell.Set(new MaterialPreset<material_cell>(pattern.Name))
                       + Units.Control(static (ref material_units units) => ref units.tessellation).Set(material_tessellation.cell))
               let next = new UnitLayout(laid, Units)
               from spaced in next.Beside.Member.Written(laid, beside)
               from bedded in next.Above.Member.Written(spaced, above)
               select bedded;
    }

    private IO<SKImage> Drawn(MaterialPreset pattern, SKSizeI size) {
        (double length, _, double beside, double above) = Numbers;
        float unit = (float)(length + beside);
        float scale = size.Width / (Lengths * unit);
        return (from held in IO.lift(Units.In(Design).ToFin(Fault.Of(RhinoReason.Missing, nameof(material_units))))
                from plain in IO.lift(() => MaterialDesign.Of(nameof(material_units), new material_units { size = held.size, breadth = held.breadth, joint = new((float)beside, (float)above) }))
                from layout in IO.lift(Of(plain).Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(material_units))))
                from laid in IO.lift(() => layout.Laid(pattern))
                from read in MaterialPieces.Of(laid, new LayoutRequest(new LayoutFace(new(-unit, -unit, 0f), new((Lengths + 1f) * unit, size.Height / scale + unit, 0f))))
                from surface in Scopes.Acquired(Calls.Of(() => SKSurface.Create(new SKImageInfo(size.Width, size.Height))))
                from outlines in Scopes.Acquired(Calls.Of(() => SKPath.ParseSvgPathData(read.Drawing().Transformed(new(scale, 0f, 0f, -scale, 0f, size.Height)).To())))
                from pen in use(() => new SKPaint { Color = s_ink, IsAntialias = true, Style = SKPaintStyle.Stroke, StrokeWidth = Weight * size.Width })
                from stroked in IO.lift(() => surface.Canvas.DrawPath(outlines, pen))
                from image in Calls.Of(() => surface.Snapshot())
                select image).Bracket();
    }
}
