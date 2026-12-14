using Eto.Drawing;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Slider;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.UI.Rows;

namespace Rasm.Grasshopper.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class WidgetSliders : Responses, IResponsive {

    // --- [STATE]

    private readonly record struct Row(Knob Knob, Slider Slider);

    private readonly IO<Seq<Knob>> _knobs;
    private Seq<Row> _rows;
    private Option<Row> _captured;

    public WidgetSliders(IO<Seq<Knob>> knobs) {
        _knobs = knobs;
        LostFocus += (_, _) => _captured.Iter(row => Ended(row, Response.Release, new Edit<double>.Cancel()));
    }

    public Responses Responder => this;

    public (SizeF Minimum, SizeF Maximum) Limits() {
        float height = Numbered.Count * StandardLayout.ParameterMinHeight;
        return (new SizeF(StandardLayout.ParameterMinWidth, height), new SizeF(StandardLayout.LargeObjectWidth, height));
    }

    private Seq<(Knob Knob, UiNumber Number)> Numbered
        => Session.Run(() => _knobs.RunSafe(), []).Choose(static knob => knob.Number(knob.Value).Map(number => (knob, number))).Strict();

    // --- [DRAWING]

    public void Paint(Context context, Skin skin, RectangleF box)
        => Arranged(box).Iter(row => {
            row.Slider.SlabThickness = skin.Shape.Thickness;
            row.Slider.Draw(context);
        });

    private Seq<Row> Arranged(RectangleF box) {
        HashMap<KnobAt, Row> prior = toHashMap(_rows.Map(static row => (row.Knob.At, row)));
        _rows = Numbered.Map(held => Current(prior.Find(held.Knob.At), held.Knob, held.Number)).Strict();
        float height = box.Height / int.Max(_rows.Count, 1);
        _rows.AsIterable().Iter((row, index) => row.Slider.Bounds = new RectangleF(box.Left, box.Top + (index * height), box.Width, height));
        return _rows;
    }

    private Row Current(Option<Row> prior, Knob knob, UiNumber number) {
        Slider slider = prior.Map(static row => row.Slider).IfNone(() => new Slider(number) { GripDisplay = GripShape.Knob, Format = "{6}" });
        Conversions.Present(!_captured.Exists(captured => ReferenceEquals(captured.Slider, slider)) && !slider.Limits.EqualsFull(number), number).Iter(slider.SetLimits);
        slider.CustomFormatting = prior.Exists(row => string.Equals(row.Knob.Caption, knob.Caption, StringComparison.Ordinal) && row.Knob.Measure == knob.Measure)
            ? slider.CustomFormatting : value => knob.Text(slider.Limits, value);
        return new Row(knob, slider);
    }

    // --- [RESPONSES]

    public override Response MouseDown(ResponseMouseArgs e)
        => Arranged(RegionBoundary).Find(row => row.Slider.Bounds.Contains(e.ContentLocation)).Match(
            Some: row => row.Slider.Responder.MouseDown(e) switch {
                Response.Capture => Captured(row),
                var response => response,
            },
            None: static () => Response.Ignored);

    public override Response MouseDrag(ResponseMouseArgs e) => Moved(row => row.Slider.Responder.MouseDrag(e));

    public override Response MouseWheel(ResponseMouseArgs e) => Moved(row => row.Slider.Responder.MouseWheel(e));

    public override Response MouseUp(ResponseMouseArgs e)
        => _captured.Match(
            Some: row => Ended(row, row.Slider.Responder.MouseUp(e), new Edit<double>.Changed(Applies: true, row.Knob.Held(row.Slider.Limits.Value))),
            None: static () => Response.Ignored);

    public override Response KeyDown(Eto.Forms.KeyEventArgs e)
        => e.Key is Eto.Forms.Keys.Escape
            ? _captured.Match(row => Ended(row, row.Slider.Responder.KeyDown(e), new Edit<double>.Cancel()), static () => Response.Ignored)
            : Moved(row => row.Slider.Responder.KeyDown(e));

    public override Response KeyUp(Eto.Forms.KeyEventArgs e) => _captured.Match(Some: row => row.Slider.Responder.KeyUp(e), None: static () => Response.Ignored);

    private Response Captured(Row row) {
        _captured = row;
        return Response.Capture;
    }

    private Response Moved(Func<Row, Response> forward)
        => _captured.Match(
            Some: row => (Before: row.Slider.Limits.Value, Response: forward(row)) switch {
                var moved when moved.Before != row.Slider.Limits.Value => Sent(row, new Edit<double>.Changed(Applies: false, row.Knob.Held(row.Slider.Limits.Value)), moved.Response),
                var moved => moved.Response,
            },
            None: static () => Response.Ignored);

    private Response Ended(Row row, Response response, Edit<double> edit) {
        _captured = None;
        return Sent(row, edit, response);
    }

    private static Response Sent(Row row, Edit<double> edit, Response response) {
        Session.Run(row.Knob.Sent(edit));
        return response;
    }
}
