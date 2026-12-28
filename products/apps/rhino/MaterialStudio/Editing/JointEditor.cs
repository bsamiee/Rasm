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
    private const float Proud = 0.004f;
    private const double Usual = 0.01;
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

    // --- [DESIGNS]

    internal static Group<StudioState> Joints { get; } = new() {
        Name = nameof(Joints),
        Shown = static state => state.Finish.Exists(static finish => !Pointed(finish.Design).IsEmpty),
        Content = static (snapshot, _) => snapshot.Targets.Head.Bind(static state => state.Finish).ToSeq()
            .Bind(static finish => Pointed(finish.Design).Bind(step => Edited(finish.Design, step)).Map(static Row<StudioState> (row) => row.Under(StudioState.Designed))),
    };

    private static Seq<MaterialStep> Pointed(MaterialDesign design) => design.Steps.Filter(static step => step.Record<material_pointing>().IsSome).Strict();

    private static Seq<Row<MaterialDesign>> Edited(MaterialDesign design, MaterialStep step) {
        MaterialPart<material_joint> joint = design.Part(step.Key, static (ref material_pointing pointing) => ref pointing.joint);
        return [
            Row.Of<MaterialDesign, MaterialPreset>("Shape", held => from now in held.Step(step.Key)
                                                                     from entry in now.Entry(nameof(material_pointing.joint))
                                                                     from preset in entry.Base
                                                                     from found in Shapes.Find(shape => string.Equals(shape.Name, preset, StringComparison.Ordinal))
                                                                     select found,
                (held, shape) => joint.Place.Bind(place => held.Edit(MaterialEdit.Preset(place, shape.Name))), static _ => new Domain<MaterialPreset>.Offered(Shapes),
                Some(new Key.Named(nameof(Shapes)).Under(joint.Property.Key))) with {
                Face = static (_, shape) => new Item<MaterialPreset>(shape.Title) { Terms = shape.Synonyms, Note = shape.Source },
            },
            Section(Width(design)).Under(StateScope.Of(joint.Property)),
        ];
    }

    private static Seq<MaterialPreset> Shapes => MaterialListing.Current.Record(nameof(material_joint)).ToSeq().Bind(static record => record.Presets);

    private static float Width(MaterialDesign design)
        => (float)design.Steps.Bind(static step => step.Parts<material_joint_width>().Choose(path => step.Lanes($"{path}.{nameof(material_joint_width.width)}")))
            .Choose(static lanes => lanes.Head).Filter(static width => width > 0d).Head.IfNone(Usual);

    // --- [DRAWING]

    internal static Field<material_joint, material_joint> Section(float width)
        => (Row.Of<material_joint, material_joint>("Section", static joint => Some(joint), static (_, next) => next) with {
            Help = "Drag an edge to rake or slope the joint, and its middle to hollow or round it.",
        }).Drawn(value => Drawn(value, width));

    private static View Drawn(Bound<material_joint> value, float width) {
        float joint = width / 2f;
        float shown = 1.5f * joint;
        PlotPlane.Cartesian plane = new(AxisRange.Validated(-Behind, Proud).ThrowIfFail(), AxisRange.Validated(-shown, shown).ThrowIfFail());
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
