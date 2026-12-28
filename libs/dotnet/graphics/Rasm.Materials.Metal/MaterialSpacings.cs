using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using UnitsNet;

namespace Rasm.Materials.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Length or angle that moves a pattern. Values are in the unit of the record")]
public sealed record SpacingControl(
    [property: Description("As an edit takes it: formed[0].boards.size")] string Place,
    Seq<double> Values,
    [property: Description("The one of its values that moves the pattern")] int Lane,
    parameter_unit Unit, double Least, double Most);

[Description("What a tile does to a pattern")]
public sealed record SpacingFit(
    [property: Description("Share the distances between its lines change by, across and along them, below 0 for closer")] Vector2 Spacing,
    [property: Description("Radians those lines turn, across and along them")] Vector2 Lean,
    [property: Description("Both as one share, 0 where the pattern closes as designed")] double Change,
    [property: Description("Sides it comes round on within the stretch of the tile, which cuts it on any other")] pattern_side_flags Closes);

[Description("Value of a control that closes a pattern")]
public sealed record SpacingValue(string Place, Seq<double> Values, [property: Description("Share the pattern then still changes by, 0 where it closes as designed")] double Change) {
    [Description("Gives the control this value")]
    public MaterialEdit Edit => MaterialEdit.Set(Place, Values);
}

[Description("Regular pattern a stage lays, as the courses of a wall or the threads of a cloth")]
public sealed unsafe class MaterialSpacing {
    private readonly MaterialSpacings _all;
    private readonly nint _address;

    public MaterialStep Step { get; }

    [Description("Record that lays it: formed[0].boards")]
    public string Place { get; }

    [Description("Steps in meters after which it comes round again, as the design states them")]
    public Pattern_steps Steps { get; }

    public Seq<SpacingControl> Controls { get; }

    internal MaterialSpacing(MaterialSpacings all, Seq<MaterialStep> steps, material_spacing* pattern) {
        (_all, _address, Step, Place, Steps) = (all, (nint)pattern, steps[(int)pattern->node], MaterialLibrary.Text(pattern->place), pattern->steps);
        Controls = toSeq(new ReadOnlySpan<material_spacing_control>(pattern->controls, (int)pattern->control_count).ToArray()).Map(static control => new SpacingControl(
            MaterialLibrary.Text(control.place), toSeq(Enumerable.Range(0, (int)control.lanes)).Map(lane => (double)control.values[lane]).Strict(),
            (int)control.lane, control.unit, control.least, control.most)).Strict();
    }

    public SpacingFit Fit(MaterialDomain.Tile tile)
        => _all.Read(tile, stated => {
            material_spacing_fit fit = MetalMaterials.Interface->spacing_fit_read((material_spacing*)_address, stated);
            return new SpacingFit(fit.spacing, fit.lean, fit.change, (pattern_side_flags)fit.closes);
        });

    [Description("For each control, the value nearest its own that leaves this pattern the least to change")]
    public Seq<SpacingValue> Closing(MaterialDomain.Tile tile)
        => Controls.Map((control, index) => _all.Read(tile, stated => {
            material_spacing_value value = MetalMaterials.Interface->spacing_value_read((material_spacing*)_address, (nuint)index, stated);
            return new SpacingValue(control.Place, toSeq(Enumerable.Range(0, (int)value.count)).Map(lane => value.lanes[lane]).Strict(), value.change);
        })).Strict();
}

[Description("Every regular pattern a design lays, and the tiles that close them. They are measured once, so it answers as often as a slider moves")]
public sealed unsafe class MaterialSpacings {
    private readonly NativeResource _rows;
    private readonly material_domain _usual;

    public Seq<MaterialSpacing> Patterns { get; }

    private MaterialSpacings(MaterialProgram program, nint rows, int count) {
        _rows = new NativeResource(rows, static _ => { }, program.Native);
        _usual = program.Usual;
        Patterns = toSeq(Enumerable.Range(0, count)).Map(index => new MaterialSpacing(this, program.Design.Steps, (material_spacing*)rows + index)).Strict();
    }

    internal static IO<MaterialSpacings> Of(MaterialProgram program)
        => MaterialLibrary.Apart(_ => program.Native.Retained(address => program.Library.Called((_, error) => {
            material_spacing* rows = null;
            nuint count = 0;
            material_status status = MetalMaterials.Interface->program_spacings_read((material_program*)address, &rows, &count, error);
            return (status, (Rows: (nint)rows, Count: (int)count));
        }, nameof(MaterialSpacings))).Map(found => new MaterialSpacings(program, found.Rows, found.Count)));

    // --- [SIZES]

    [Description("Widths nearest that of the tile at which every pattern closes. With a stretch of 0 none of them changes")]
    public (Option<Length> Shorter, Option<Length> Longer) Widths(MaterialDomain.Tile tile)
        => Read(tile, stated => Sizes(MetalMaterials.Interface->spacings_across_read((material_spacing*)_rows.DangerousGetHandle(), (nuint)Patterns.Count, stated)));

    [Description("Heights, as the widths")]
    public (Option<Length> Shorter, Option<Length> Longer) Heights(MaterialDomain.Tile tile)
        => Read(tile, stated => Sizes(MetalMaterials.Interface->spacings_down_read((material_spacing*)_rows.DangerousGetHandle(), (nuint)Patterns.Count, stated)));

    private static (Option<Length> Shorter, Option<Length> Longer) Sizes(material_tile_sizes sizes) {
        return (Side(sizes.shorter), Side(sizes.longer));

        static Option<Length> Side(float meters) => meters > 0f ? Some(Length.FromMeters(meters)) : None;
    }

    internal T Read<T>(MaterialDomain.Tile tile, Func<material_tile, T> read) {
        float width = tile.Width.Map(static stated => (float)stated.Meters).IfNone(_usual.placement.texel);
        material_tile stated = new() {
            width = tile.Edges.Across == WrapMode.Periodic ? width : 0f,
            height = tile.Edges.Down == WrapMode.Periodic ? width * tile.Extent.Height / tile.Extent.Width : 0f,
            stretch = tile.Stretch.IfNone(_usual.stretch),
        };
        return _rows.Retained(_ => read(stated));
    }
}
