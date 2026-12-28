using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Materials;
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
    private const float Proud = 0.004f;
    private const int Steps = 32;
    private static readonly ElementStyle s_unit = Filled(0.3f);
    private static readonly ElementStyle s_mortar = Filled(0.12f);

    private static ElementStyle Filled(float alpha) => ElementStyle.Styled(new StyleRole(), new ViewStyle {
        Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Ink(Ink.Strong) { Alpha = Fraction.Create(alpha) })),
    });

    // --- [SECTION]

    extension(material_joint joint) {
        internal float Depth(float at)
            => joint.recess + 0.5f * float.Abs(joint.splay) + joint.hollow * (1f - float.Pow(float.Abs(at), joint.fullness))
                + 0.5f * joint.splay * at * float.Sin(joint.shed);

        private material_joint Edged(float foot, float head) {
            float shed = float.Abs(float.Sin(joint.shed)) > 0.5f ? joint.shed : float.Pi / 2f;
            float splay = (head - foot) / float.Sin(shed);
            return joint with { recess = foot - 0.5f * float.Abs(splay) + 0.5f * splay * float.Sin(shed), splay = splay, shed = shed };
        }
    }

    internal static Grips<material_joint> Points(float width) {
        return Grips.Fixed(
            Point(-1f, static (joint, depth) => joint.Edged(depth, joint.Depth(1f))),
            Point(0f, static (joint, depth) => joint with { hollow = depth - joint.recess - 0.5f * float.Abs(joint.splay) }),
            Point(1f, static (joint, depth) => joint.Edged(joint.Depth(-1f), depth)));

        Lens<material_joint, Vector2> Point(float at, Func<material_joint, float, material_joint> moved)
            => Lens<material_joint, Vector2>.New(joint => new Vector2(-joint.Depth(at), at * width / 2f), to => joint => moved(joint, -to.X));
    }

    // --- [DRAWING]

    internal static Field<material_joint, material_joint> Section(float width)
        => (Row.Of<material_joint, material_joint>("Section", static joint => Some(joint), static (_, next) => next) with {
            Help = "Drag an edge to rake or slope the joint, and its middle to hollow or round it.",
        }).Drawn(value => Drawn(value, width));

    private static View Drawn(Bound<material_joint> value, float width) {
        float joint = width / 2f;
        float shown = 1.5f * joint;
        PlotPlane.Cartesian plane = new(new Axis.Linear(AxisRange.Validated(-Behind, Proud).ThrowIfFail()), new Axis.Linear(AxisRange.Validated(-shown, shown).ThrowIfFail()));
        return new Interaction.Drag<material_joint>(value, Points(width)).Drawn(plane, [
            Unit(-shown, -joint), Unit(joint, shown),
            .. value.Value.Map<View>(held => Closed(s_mortar, [
                .. toSeq(Range(0, Steps + 1)).Map(step => 2f * step / Steps - 1f).Map(at => new Vector2(-held.Depth(at), at * joint)),
                new Vector2(-Behind, joint), new Vector2(-Behind, -joint),
            ])).ToSeq(),
        ]) with {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength((Behind + Proud) * Enlarged)), new Sizing.Fixed(new StyleLength(2f * shown * Enlarged))),
            Spoken = Accessible.Derived with { Role = AccessRole.Group, Label = value.Name },
        };

        static View Unit(float low, float high)
            => Closed(s_unit, [new Vector2(-Behind, low), new Vector2(0f, low), new Vector2(0f, high), new Vector2(-Behind, high)]);

        static View Closed(ElementStyle style, Seq<Vector2> corners) => new View.Mark(new Figure.Path(corners) { Closed = true }) { Inspect = false, Style = style };
    }
}
