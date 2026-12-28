using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using UnitsNet;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SpacingControl(string Place) {
    public bool IsAngle { get; init; }

    internal material_spacing_number Number { get; init; }
}

public sealed record SpacingValue(string Place, double Value, double Change) {
    public MaterialEdit Edit => MaterialEdit.Set(Place, Value);
}

public sealed record SpacingSteps(
    Vector2 AlongMeters,
    Vector2 UpMeters,
    Angle Turn);

public sealed record SpacingFit(
    (double Across, double Along) Spacing,
    (Angle Across, Angle Along) Turn,
    double Change,
    (bool Across, bool Down) Cuts);

public sealed unsafe class MaterialSpacing {
    private readonly MaterialSpacings _all;
    private readonly shading_pattern_steps _steps;

    public MaterialStep Step { get; }

    public string Place { get; }

    public int Pattern { get; }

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

    public Seq<SpacingValue> Closing(MaterialDomain.Tile tile)
        => Controls.Map(control => {
            material_spacing_value found = _all.Library.Table->spacing_value_read(_steps, control.Number, _all.Sides(tile));
            return new SpacingValue(control.Place, found.value, found.change);
        }).Strict();
}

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
            scheduling_status status = program.Library.Table->program_spacings_read((material_program*)address, &rows, &count, error);
            return (status, toSeq(new ReadOnlySpan<material_spacing>(rows, checked((int)count)).ToArray()));
        }, nameof(MaterialSpacings)).Map(rows => new MaterialSpacings(program, rows))));

    // --- [SIZES]

    public (Option<UnitsNet.Length> Shorter, Option<UnitsNet.Length> Longer) Widths(MaterialDomain.Tile tile) {
        fixed (shading_pattern_steps* first = _steps)
            return Sizes(Library.Table->spacings_across_read(first, (nuint)_steps.Length, Sides(tile)));
    }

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
