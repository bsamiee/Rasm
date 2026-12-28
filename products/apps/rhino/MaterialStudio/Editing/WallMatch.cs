using System.Collections.Generic;
using System.Linq.Expressions;
using System.Numerics;
using System.Runtime.Intrinsics;
using MaterialStudio.Library;
using MaterialStudio.Repairs;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record WallMatch(double Length, double Height, double Upright, double Bed, MaterialPreset Bond, Unicolour Mortar, double Grain, double Contrast) {
    public double Years { get; init; }
    public bool Cleaned { get; init; }

    private readonly record struct Band(int Start, int End) {
        internal double Middle => (Start + End - 1) / 2d;
        internal int Width => End - Start;
    }

    // --- [MEASUREMENT]

    internal static Fin<Option<WallMatch>> Read(Photo photo, PhotoRegion region, PictureAppearance look, double years)
        => from part in region.Within(photo.Pixels.Size, photo.FocalLength)
           from match in part.Width.Traverse(width => part.Swatch(photo.Pixels, photo.Pixels.Size.ShortSide)
               .Map(picture => Measured(picture, (double)width.Meters, look, years))).As()
           select match.Bind(identity);

    private static Option<WallMatch> Measured(PixelFrame picture, double width, PictureAppearance look, double years) {
        (int across, int down) = (picture.Size.Width, picture.Size.Height);
        double pitch = width / across;
        Vector3[] rows = [.. Enumerable.Range(0, down).Select(y => Mean(across, x => picture[y * across + x].AsVector3()))];
        Vector3 ground = Mean(down, y => rows[y]);
        Vector3 far = rows.OrderByDescending(color => Vector3.DistanceSquared(color, ground)).ElementAt(down / 32);
        Band[] beds = Joints(rows, far, ground);
        return beds.Length < 2 ? None : Courses();

        Option<WallMatch> Courses() {
            Vector3 mortar = Mean(beds.Length, i => rows[(int)beds[i].Middle]);
            double bed = Median(beds.Select(static joint => (double)joint.Width));
            double rise = Median(beds.Zip(beds.Skip(1), static (a, b) => b.Middle - a.Middle));
            Band[][] courses = [.. beds.Zip(beds.Skip(1), static (a, b) => new Band(a.End, b.Start))
                .Where(row => row.Width > bed && row.Width <= 1.5d * rise)
                .Select(row => Joints([.. Enumerable.Range(0, across).Select(x => Mean(row.Width, y => picture[(row.Start + y) * across + x].AsVector3()))], mortar, ground)
                    .Where(joint => joint.Width < rise / 2d).ToArray()).Where(static joints => joints.Length > 1)];
            double[][] spans = [.. courses.Select(joints => joints.Zip(joints.Skip(1), static (a, b) => b.Middle - a.Middle).ToArray())];
            double[] all = [.. spans.SelectMany(static row => row).Where(span => span > rise / 2d).Order()];
            return all.Length is 0 ? None : Matched();

            WallMatch Matched() {
                double beside = Median(courses.SelectMany(static course => course).Select(static joint => (double)joint.Width));
                double longSide = all[3 * all.Length / 4];
                bool mixed = all[all.Length / 4] < 0.7d * longSide;
                bool headers = longSide < 2d * rise;
                bool alternating = spans.Where(row => row.Any(span => span < 0.7d * longSide) && row.Any(span => span >= 0.7d * longSide)).Skip(spans.Length / 2).Any();
                bool aligned = courses.Zip(courses.Skip(1), (a, b) => a.Where(joint => b.Any(next => double.Abs(next.Middle - joint.Middle) < longSide / 4d)).Skip(a.Length / 2).Any())
                    .Where(static same => same).Skip((courses.Length - 1) / 2).Any();
                MaterialPreset pattern = (mixed, alternating, headers, aligned) switch {
                    (true, true, _, _) => MaterialPresets.material_bond_flemish,
                    (true, false, _, _) => MaterialPresets.material_bond_english,
                    (_, _, true, _) => MaterialPresets.material_bond_header,
                    (_, _, _, true) => MaterialPresets.material_bond_stack,
                    _ => MaterialPresets.material_bond_running,
                };
                (double grain, double contrast) = look.Texture.Bind(texture => toSeq(texture.Octaves.Map((octave, index) =>
                        (Pitch: double.ScaleB(width * texture.Finest, index), Contrast: (double)octave.contrast))
                    .Where(row => row.Pitch <= bed * pitch).OrderByDescending(static row => row.Contrast)).Head).IfNone((pitch, 0d));
                return new WallMatch(((headers && !mixed ? 2d : 1d) * longSide - beside) * pitch, (rise - bed) * pitch, beside * pitch, bed * pitch, pattern,
                    new Unicolour(ColourSpace.RgbLinear, mortar.X, mortar.Y, mortar.Z), grain, double.Min(1d, contrast)) { Years = years };
            }
        }

        static Vector3 Mean(int count, Func<int, Vector3> at)
            => Enumerable.Range(0, count).Aggregate(Vector3.Zero, (sum, index) => sum + at(index)) / count;

        static double Median(IEnumerable<double> samples) {
            double[] ordered = [.. samples.Order()];
            return (ordered[(ordered.Length - 1) / 2] + ordered[ordered.Length / 2]) / 2d;
        }

        static Band[] Joints(Vector3[] colors, Vector3 mortar, Vector3 brick) {
            bool Inside(int at) => at >= 0 && at < colors.Length && Vector3.DistanceSquared(colors[at], mortar) < Vector3.DistanceSquared(colors[at], brick);
            return [.. Enumerable.Range(0, colors.Length + 1).Where(at => Inside(at) != Inside(at - 1)).Chunk(2)
                .Select(static bounds => new Band(bounds[0], bounds[1])).Where(band => band.Start > 0 && band.End < colors.Length)];
        }
    }

    // --- [DESIGN]

    internal Fin<MaterialDesign> Applied(MaterialDesign design, Blend blend, Seq<string> clays) {
        string fresh = Named("New");
        string standing = Named(Cleaned ? "As it stands" : "As it stands (weathered face)");
        string pointing = design.Unused("Pointing");
        string deposit = design.Unused("Dust");
        MaterialControl<material_units> units = blend.Units;
        return from kiln in blend.Kiln.ToFin(Fault.Of(RhinoReason.Missing, nameof(material_clay)))
               let textured = clays.Fold(MaterialEdit.Empty, (edit, name) => {
                   MaterialControl<material_matrix> matrix = kiln.Clays.Row<material_clay>(name).Control(static (ref material_clay clay) => ref clay.body.matrix);
                   return edit + matrix.Control(static (ref material_matrix held) => ref held.pitch).Set((float)Grain)
                       + matrix.Control(static (ref material_matrix held) => ref held.speckle).Set((float)Contrast);
               })
               from laid in design.Edit(textured + units.Control(static (ref material_units held) => ref held.bond).Set(Bond)
                   + units.Control(static (ref material_units held) => ref held.size).Set(Vector64.Create((float)Length, (float)Height))
                   + units.Control(static (ref material_units held) => ref held.joint).Set(Vector64.Create((float)Upright, (float)Bed))
                   + (design.Controls<material_pointing>().IsEmpty ? MaterialEdit.Add(pointing, MaterialPresets.material_pointing_lime) : MaterialEdit.Empty))
               from mortar in laid.Controls<material_pointing>().Last.ToFin(Fault.Of(RhinoReason.Missing, nameof(material_pointing)))
               from dated in laid.Edit(mortar.Control(static (ref material_pointing held) => ref held.mortar.matrix.body.color).Set(Gamut.StandardRgb.Linear(Mortar).AsVector3())
                   + (laid.Step(RepairPlan.Years).IsNone ? MaterialEdit.Field(RepairPlan.Years, new field_value { most = (float)Years, unit = parameter_unit.year }) : MaterialEdit.Empty)
                   + (laid.Followers(RepairPlan.Years).IsEmpty ? MaterialEdit.Add(deposit, MaterialPresets.material_dust_city_sill, StageList.Weathered)
                       + laid.Control(deposit, static (ref material_dust dust) => ref dust.years).Follow(RepairPlan.Years) : MaterialEdit.Empty))
               let age = dated.Control(RepairPlan.Years, static (ref field_value value) => ref value.value)
               from both in dated.Edit(age.Set(Vector4.Zero) + MaterialEdit.Approve(fresh, None) + age.Set(Vector4.Zero).In(fresh) + MaterialEdit.Approve(standing, None)
                   + age.Set(new Vector4((float)Years)).In(standing))
               from shown in both.In(standing)
               select shown;

        string Named(string name) => MaterialDesign.Unused(name, wanted => design.States.Exists(row => string.Equals(row.Name, wanted, StringComparison.Ordinal)));
    }

    // --- [ROWS]

    internal static Group<WallMatch> Rows(Blend blend)
        => new(
            Distance(static held => held.Length), Distance(static held => held.Height), Distance(static held => held.Upright) with { Name = "Upright joint" },
            Distance(static held => held.Bed) with { Name = "Bed joint" },
            Row.Of(Property.Of(static (WallMatch held) => held.Bond) with {
                Domain = _ => new Domain<MaterialPreset>.Offered(blend.Units.Control(static (ref material_units units) => ref units.bond).Presets),
            }) with { Face = static (_, bond) => new Item<MaterialPreset>(bond.Title), Help = "Estimated from the lengths and offsets of successive courses. Choose another bond if the crop hides a repeat." },
            Row.Of(static (WallMatch held) => held.Mortar),
            Distance(static held => held.Grain) with { Name = "Grain spacing" },
            Row.Of(Property.Of(static (WallMatch held) => held.Contrast) with { Domain = static _ => new Domain<double>.Measured(Scale.Percent) }) with { Name = "Grain contrast" },
            Row.Of(Property.Of(static (WallMatch held) => held.Years) with { Domain = static _ => new Domain<double>.Measured(Scale.Free.Within(double.Epsilon, 1000d)) }) with { Name = "Years since laying", Help = "Enter the known age. The starting value comes from the design or the sample sheet. The photograph cannot date the wall." },
            Row.Of(static (WallMatch held) => held.Cleaned) with {
                Name = "Cleaned or broken brick",
                Help = "Dirt and clay cannot be separated by color. Leave off to label the sample as a weathered face. Use a clean or broken face to estimate new clay.",
            }) { Name = "Match this wall" };

    private static Field<WallMatch, double> Distance(Expression<Func<WallMatch, double>> read)
        => Row.Of(Property.Of(read) with { Domain = static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon)) });
}
