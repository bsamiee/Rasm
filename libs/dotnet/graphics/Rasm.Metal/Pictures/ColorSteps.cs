using System.ComponentModel;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.ClangSharp;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A step of color at one pixel, by its code, or by a function another library brings")]
internal sealed record ColorStep(imaging_color_step_code Code, BoundRecord Record) {
    [Description("Library and name of a function that is brought, with the form of the color it takes and leaves")]
    internal Option<(Assembly Library, string Function, shading_color_alpha Alpha, Seq<scheduling_constant> Constants)> Brought { get; init; }

    [Description("Its record behind a header, as a program holds one step after the other")]
    internal BoundRecord Row {
        get {
            int header = Unsafe.SizeOf<imaging_color_step>();
            int rest = -Record.Bytes.Length & (header - 1);
            return BoundRecord.Stacked([
                BoundRecord.Of(new imaging_color_step { stride = (uint)(header + Record.Bytes.Length + rest), code = Code }), Record, new BoundRecord(new byte[rest], []),
            ]);
        }
    }

    internal static ColorStep Of(imaging_color_step_code code) => new(code, new BoundRecord(default, []));

    internal static ColorStep Of<T>(imaging_color_step_code code, T record) where T : unmanaged => new(code, BoundRecord.Of(record));

    internal static ColorStep Of<T>(imaging_color_step_code code, Func<Func<KernelResource, shading_texture_table>, T> record) where T : unmanaged
        => new(code, BoundRecord.Of(bind => record(source => bind(source))));

    [Description("Works over a shape, whose header stands in the record and whose steps stand behind it")]
    internal static Fin<ColorStep> Shaped(DistanceField field, Matrix3x2 frame, Func<field_program, ColorStep> step)
        => KernelRecord.Plain(field, frame).Map(shape => (Head: step(shape.Header), Steps: KernelRecord.Walked(shape)))
            .Map(static drawn => drawn.Head with { Record = drawn.Head.Record.Followed(drawn.Steps) });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class ColorSteps {
    [Description("Form a program takes the color of a picture in. Numbers pass as they stand, those of the last channel too")]
    internal static shading_color_alpha Form(this PixelContent content) => content is PixelContent.Values ? shading_color_alpha.straight : content.Code();

    [Description("Whether steps run as one program, which holds the functions of one other library. A step of ACES reads a table the plan makes")]
    internal static bool Joins(this Seq<ColorStep> steps)
        => steps.Count <= (int)imaging_color_program_limit.steps
            && steps.Sum(static step => step.Record.Handles.Count + (step.Code is imaging_color_step_code.aces ? 1 : 0)) <= (int)imaging_color_program_limit.textures
            && steps.Choose(static step => step.Brought).Map(static brought => brought.Library).Distinct().Count <= 1;

    [Description("Steps over a picture as one pass, or its copy without one. The textures stand in the order the steps bind them, and the rest of the work is the caller's")]
    internal static PlannedOperation Stated(imaging_color_work work, uint[] extent, PlannedSource picture, Seq<ColorStep> steps = default, Seq<PlannedSource> textures = default) {
        BoundRecord program = BoundRecord.Stacked(steps.Map(static step => step.Row));
        Option<Assembly> library = steps.Choose(static step => step.Brought).Map(static brought => brought.Library).Head;
        return PlannedOperation.Of(nameof(Planners.imaging_color_plan), pins => work with {
            extent = extent,
            steps = pins.Of(program.Bytes),
            bytes = (nuint)program.Bytes.Length,
            step_count = (uint)steps.Count,
            functions = pins.Of<imaging_color_function>(library.Map(_ => steps.Map(step => Named(step, pins)).ToArray()).IfNone([])),
            textures = pins.Of<imaging_color_texture>(program.Handles.Map(static handle => new imaging_color_texture {
                offset = (uint)handle.Offset, solid = (handle.Source is KernelVolume).Flag,
            }).ToArray()),
            texture_count = (uint)program.Handles.Count,
        }, imaging_color_role.shown, (imaging_color_role.picture, picture).Cons(textures.Map(static (texture, index) => (imaging_color_role.textures + (uint)index, texture)))) with {
            Library = library.IfNone(typeof(ColorSteps).Assembly),
        };
    }

    private static imaging_color_function Named(ColorStep step, PinnedMemory pins)
        => step.Brought.Map(brought => new imaging_color_function {
            name = pins.Text(brought.Function), alpha = brought.Alpha,
            constants = pins.Of<scheduling_constant>(brought.Constants.ToArray()), constant_count = (nuint)brought.Constants.Count,
        }).IfNone(default(imaging_color_function));
}
