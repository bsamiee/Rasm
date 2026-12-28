using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class JointEditor {
    private const float Enlarged = 5f * 72f / 0.0254f;
    private const float Behind = 0.014f;
    private const float Proud = 0.006f;
    private const double Usual = 0.01;
    private const int Steps = 32;
    private static readonly ElementStyle s_unit = Filled(0.3f);
    private static readonly ElementStyle s_mortar = Filled(0.12f);

    private static ElementStyle Filled(float alpha) => ElementStyle.Styled(new StyleRole(), new ViewStyle {
        Fills = Seq<Paint>(new ColorValue.Ink(Ink.Strong) { Alpha = Fraction.Clamped(alpha) }),
    });

    // --- [SECTION]

    extension(material_joint joint) {
        private float Lined(float at, float width)
            => joint.line.width > 0f ? joint.line.rise * float.Max(0f, 1f - float.Pow(float.Abs(at) * width / joint.line.width, float.Max(joint.line.fullness, 0.1f))) : 0f;

        private float Depth(float at, float width)
            => joint.recess + 0.5f * float.Abs(joint.splay) + joint.hollow * (1f - float.Pow(float.Abs(at), joint.fullness))
                + 0.5f * joint.splay * at * float.Sin(joint.shed) - joint.Lined(at, width);

        private material_joint Edged(float foot, float head) {
            float shed = float.Abs(float.Sin(joint.shed)) > 0.5f ? joint.shed : float.Pi / 2f;
            float splay = (head - foot) / float.Sin(shed);
            return joint with { recess = foot - 0.5f * float.Abs(splay) + 0.5f * splay * float.Sin(shed), splay = splay, shed = shed };
        }
    }

    private static Grips<material_joint> Points(float width) {
        return Grips.Fixed(
            Point(-1f, (joint, depth) => joint.Edged(depth, joint.Depth(1f, width))),
            Point(0f, (joint, depth) => joint with { hollow = depth + joint.Lined(0f, width) - joint.recess - 0.5f * float.Abs(joint.splay) }),
            Point(1f, (joint, depth) => joint.Edged(joint.Depth(-1f, width), depth)));

        Lens<material_joint, Vector2> Point(float at, Func<material_joint, float, material_joint> moved)
            => Lens<material_joint, Vector2>.New(joint => new Vector2(-joint.Depth(at, width), at * width / 2f), to => joint => moved(joint, -to.X));
    }

    // --- [DESIGNS]

    internal static Group<StudioState> Joints { get; } = new() {
        Name = nameof(Joints),
        Shown = static state => state.Finish.Exists(static finish => !finish.Design.Controls<material_pointing>().IsEmpty),
        Content = static (snapshot, _) => snapshot.Targets.Head.Bind(static state => state.Finish).ToSeq()
            .Bind(static finish => finish.Design.Controls<material_pointing>().Bind(pointing => Edited(finish.Design, pointing)).Map(static Row<StudioState> (row) => row.Under(StudioState.Designed))),
    };

    private static Seq<Row<MaterialDesign>> Edited(MaterialDesign design, MaterialControl<material_pointing> pointing) {
        MaterialControl<material_joint> joint = pointing.Control(static (ref material_pointing held) => ref held.joint);
        float width = Width(design);
        return [
            joint.Preset with { Name = "Shape" },
            (Row.Of(joint.Property) with { Name = "Section", Help = "Drag an edge to rake or slope the joint, and its middle to hollow or round it." }).Drawn(held => Drawn(held, width)),
        ];
    }

    private static float Width(MaterialDesign design)
        => (float)UnitLayout.Of(design).Last.Map(static layout => layout.Numbers.Beside).Filter(static width => width > 0d).IfNone(Usual);

    // --- [DRAWING]

    private static View Drawn(Bound<material_joint> value, float width) {
        float joint = width / 2f;
        float shown = 1.5f * joint;
        PlotPlane.Cartesian plane = new(AxisRange.Validated(-Behind, Proud).ThrowIfFail(), AxisRange.Validated(-shown, shown).ThrowIfFail());
        return new Interaction.Drag<material_joint>(value, Points(width)).Drawn(plane, [
            Unit(-shown, -joint), Unit(joint, shown),
            .. value.Value.Map<View>(held => Closed(s_mortar, [
                .. toSeq(Range(0, Steps + 1)).Map(step => 2f * step / Steps - 1f).Map(at => new Vector2(-held.Depth(at, width), at * joint)),
                new Vector2(-Behind, joint), new Vector2(-Behind, -joint),
            ])).ToSeq(),
        ]) with {
            Width = new Sizing.Fixed(new StyleLength((Behind + Proud) * Enlarged)),
            Height = new Sizing.Fixed(new StyleLength(2f * shown * Enlarged)),
            Accessibility = new() { Role = AccessibilityRole.Group, Label = value.Name },
        };

        static View Unit(float low, float high)
            => Closed(s_unit, [new Vector2(-Behind, low), new Vector2(0f, low), new Vector2(0f, high), new Vector2(-Behind, high)]);

        static View Closed(ElementStyle style, Seq<Vector2> corners) => new View.Mark(new Figure.Path(corners) { Closed = true }) { Inspect = false, Style = style };
    }
}
