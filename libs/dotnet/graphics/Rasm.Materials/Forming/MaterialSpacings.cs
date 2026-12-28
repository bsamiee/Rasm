using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using UnitsNet;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Length or angle that moves a pattern")]
public sealed record SpacingControl([property: Description("As an edit takes it: formed[0].boards.size[1]")] string Place) {
    [Description("An angle in radians, in place of a length in meters")]
    public bool IsAngle { get; init; }

    internal material_spacing_number Number { get; init; }
}

[Description("Value of a control that closes a pattern")]
public sealed record SpacingValue(string Place, double Value, [property: Description("Share the pattern then still changes by, 0 where it closes as designed")] double Change) {
    [Description("Gives the control this value")]
    public MaterialEdit Edit => MaterialEdit.Set(Place, Value);
}

[Description("Steps after which a pattern comes round again, to the right and down in its own upright frame")]
public sealed record SpacingSteps(
    [property: Description("0 where nothing repeats")] Vector2 AlongMeters,
    [property: Description("A step in another direction, 0 for lines that stand one step apart and never end")] Vector2 UpMeters,
    [property: Description("Turn of that frame from right and down")] Angle Turn);

[Description("What a tile does to a pattern")]
public sealed record SpacingFit(
    [property: Description("Share the distances between its lines change by to close the tile, across and along them, below 0 for closer")] (double Across, double Along) Spacing,
    [property: Description("How far those lines turn")] (Angle Across, Angle Along) Turn,
    [property: Description("Both as the one share a stretch is compared with, under 0.0001 where the pattern closes as designed")] double Change,
    [property: Description("Sides where the tile cuts it, as no change within the stretch brings it round there")] (bool Across, bool Down) Cuts);

[Description("Regular pattern a stage lays, as the courses of a wall or the threads of a cloth")]
public sealed unsafe class MaterialSpacing {
    private readonly MaterialSpacings _all;
    private readonly shading_pattern_steps _steps;

    public MaterialStep Step { get; }

    [Description("Record that lays it: formed[0].boards")]
    public string Place { get; }

    [Description("Which of the patterns of that record, from 0. With the place it names the same pattern after an edit")]
    public int Pattern { get; }

    [Description("As the design states them")]
    public SpacingSteps Steps => new(_steps.along, _steps.up, Angle.FromRadians(_steps.angle));

    public Seq<SpacingControl> Controls { get; }

    internal MaterialSpacing(MaterialSpacings all, Seq<MaterialStep> steps, material_spacing row) {
        (_all, Step, Place, Pattern, _steps) = (all, steps[(int)row.node], MaterialLibrary.Text(row.place), (int)row.pattern, row.steps);
        Controls = toSeq(new ReadOnlySpan<material_spacing_control>(row.controls, checked((int)row.control_count)).ToArray()).Map(static control =>
            new SpacingControl(MaterialLibrary.Text(control.place)) { IsAngle = control.unit is parameter_unit.radian, Number = control.number }).Strict();
    }

    public SpacingFit Fit(MaterialDomain.Tile tile) {
        material_spacing_fit fit = _all.Library.Table->spacing_fit_read(_steps, _all.Sides(tile));
        return new((fit.spacing.X, fit.spacing.Y), (Angle.FromRadians(fit.lean.X), Angle.FromRadians(fit.lean.Y)), fit.change,
            (fit.cuts.HasFlag(shading_pattern_side_flags.across), fit.cuts.HasFlag(shading_pattern_side_flags.down)));
    }

    [Description("For each control, the value nearest its own that leaves this pattern the least to change")]
    public Seq<SpacingValue> Closing(MaterialDomain.Tile tile)
        => Controls.Map(control => {
            material_spacing_value found = _all.Library.Table->spacing_value_read(_steps, control.Number, _all.Sides(tile));
            return new SpacingValue(control.Place, found.value, found.change);
        }).Strict();
}

[Description("Every regular pattern a design lays, and the tiles that close them. They are measured once, so it answers as often as a slider moves")]
public sealed unsafe class MaterialSpacings {
    private readonly material_domain _usual;
    private readonly shading_pattern_steps[] _steps;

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
    public (Option<UnitsNet.Length> Shorter, Option<UnitsNet.Length> Longer) Widths(MaterialDomain.Tile tile) {
        fixed (shading_pattern_steps* first = _steps)
            return Sizes(Library.Table->spacings_across_read(first, (nuint)_steps.Length, Sides(tile)));
    }

    [Description("Heights, as the widths")]
    public (Option<UnitsNet.Length> Shorter, Option<UnitsNet.Length> Longer) Heights(MaterialDomain.Tile tile) {
        fixed (shading_pattern_steps* first = _steps)
            return Sizes(Library.Table->spacings_down_read(first, (nuint)_steps.Length, Sides(tile)));
    }

    private static (Option<UnitsNet.Length> Shorter, Option<UnitsNet.Length> Longer) Sizes(material_tile_sizes sizes) {
        return (Side(sizes.shorter), Side(sizes.longer));

        static Option<UnitsNet.Length> Side(float meters) => meters > 0f ? Some(UnitsNet.Length.FromMeters(meters)) : None;
    }

    internal material_tile Sides(MaterialDomain.Tile tile) {
        float width = tile.Width.Map(static stated => (float)stated.Meters).IfNone(_usual.placement.texel);
        return new() {
            width = tile.Edges.Across is WrapMode.Periodic ? width : 0f,
            height = tile.Edges.Down is WrapMode.Periodic ? width * tile.Extent.Height / tile.Extent.Width : 0f,
            stretch = tile.Stretch.IfNone(_usual.stretch),
        };
    }
}
