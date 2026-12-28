using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using UnitsNet;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Length or angle that moves a pattern. Its numbers are in the unit of the record")]
public sealed record SpacingControl(
    [property: Description("As an edit takes it: formed[0].boards.size[1]")] string Place,
    parameter_unit Unit, double Value, double Least, double Most) {
    internal material_spacing_number Number { get; init; }
}

[Description("What a tile does to a pattern")]
public sealed record SpacingFit(
    [property: Description("Share the distances between its lines change by, across and along them, below 0 for closer")] Vector2 Spacing,
    [property: Description("Radians those lines turn, across and along them")] Vector2 Lean,
    [property: Description("Both as one share, 0 where the pattern closes as designed")] double Change,
    [property: Description("Sides where the tile cuts it, as nothing within its stretch brings the pattern round there")] pattern_side_flags Cuts);

[Description("Value of a control that closes a pattern")]
public sealed record SpacingValue(string Place, double Value, [property: Description("Share the pattern then still changes by, 0 where it closes as designed")] double Change) {
    [Description("Gives the control this value")]
    public MaterialEdit Edit => MaterialEdit.Set(Place, Value);
}

[Description("Regular pattern a stage lays, as the courses of a wall or the threads of a cloth")]
public sealed unsafe class MaterialSpacing {
    private readonly MaterialSpacings _all;

    public MaterialStep Step { get; }

    [Description("Record that lays it: formed[0].boards")]
    public string Place { get; }

    [Description("Which of the patterns of that record, from 0. With the place it names the same pattern after an edit")]
    public int Pattern { get; }

    [Description("Steps in meters after which it comes round again, as the design states them")]
    public Pattern_steps Steps { get; }

    public Seq<SpacingControl> Controls { get; }

    internal MaterialSpacing(MaterialSpacings all, Seq<MaterialStep> steps, material_spacing row) {
        (_all, Step, Place, Pattern, Steps) = (all, steps[(int)row.node], MaterialLibrary.Text(row.place), (int)row.pattern, row.steps);
        Controls = toSeq(new ReadOnlySpan<material_spacing_control>(row.controls, checked((int)row.control_count)).ToArray()).Map(static control =>
            new SpacingControl(MaterialLibrary.Text(control.place), control.unit, control.number.value, control.number.least, control.number.most) { Number = control.number }).Strict();
    }

    public SpacingFit Fit(MaterialDomain.Tile tile) {
        material_spacing_fit fit = _all.Library.Table->spacing_fit_read(Steps, _all.Sides(tile));
        return new(fit.spacing, fit.lean, fit.change, fit.cuts);
    }

    [Description("For each control, the value nearest its own that leaves this pattern the least to change")]
    public Seq<SpacingValue> Closing(MaterialDomain.Tile tile)
        => Controls.Map(control => {
            material_spacing_value found = _all.Library.Table->spacing_value_read(Steps, control.Number, _all.Sides(tile));
            return new SpacingValue(control.Place, found.value, found.change);
        }).Strict();
}

[Description("Every regular pattern a design lays, and the tiles that close them. They are measured once, so it answers as often as a slider moves")]
public sealed unsafe class MaterialSpacings {
    private readonly material_domain _usual;
    private readonly Pattern_steps[] _steps;

    internal MaterialLibrary Library { get; }

    public Seq<MaterialSpacing> Patterns { get; }

    private MaterialSpacings(MaterialProgram program, Seq<material_spacing> rows) {
        (Library, _usual, _steps) = (program.Library, program.Usual, [.. rows.Map(static row => row.steps)]);
        Patterns = rows.Map(row => new MaterialSpacing(this, program.Design.Steps, row)).Strict();
    }

    internal static IO<MaterialSpacings> Of(MaterialProgram program)
        => MaterialLibrary.Apart(_ => program.Native.Retained(address => program.Library.Called((_, error) => {
            material_spacing* rows = null;
            nuint count = 0;
            material_status status = program.Library.Table->program_spacings_read((material_program*)address, &rows, &count, error);
            return (status, toSeq(new ReadOnlySpan<material_spacing>(rows, checked((int)count)).ToArray()));
        }, nameof(MaterialSpacings)).Map(rows => new MaterialSpacings(program, rows))));

    // --- [SIZES]

    [Description("Widths nearest that of the tile at which every pattern closes. With a stretch of 0 none of them changes")]
    public (Option<Length> Shorter, Option<Length> Longer) Widths(MaterialDomain.Tile tile) {
        fixed (Pattern_steps* first = _steps)
            return Sizes(Library.Table->spacings_across_read(first, (nuint)_steps.Length, Sides(tile)));
    }

    [Description("Heights, as the widths")]
    public (Option<Length> Shorter, Option<Length> Longer) Heights(MaterialDomain.Tile tile) {
        fixed (Pattern_steps* first = _steps)
            return Sizes(Library.Table->spacings_down_read(first, (nuint)_steps.Length, Sides(tile)));
    }

    private static (Option<Length> Shorter, Option<Length> Longer) Sizes(material_tile_sizes sizes) {
        return (Side(sizes.shorter), Side(sizes.longer));

        static Option<Length> Side(float meters) => meters > 0f ? Some(Length.FromMeters(meters)) : None;
    }

    internal material_tile Sides(MaterialDomain.Tile tile) {
        float width = tile.Width.Map(static stated => (float)stated.Meters).IfNone(_usual.placement.texel);
        return new() {
            width = tile.Edges.Across == WrapMode.Periodic ? width : 0f,
            height = tile.Edges.Down == WrapMode.Periodic ? width * tile.Extent.Height / tile.Extent.Width : 0f,
            stretch = tile.Stretch.IfNone(_usual.stretch),
        };
    }
}
