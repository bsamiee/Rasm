using Eto.Drawing;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.UI;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.UI.Slider;
using Rasm.Rhino;
using Rasm.Rhino.UI.Rows;

namespace Rasm.Grasshopper.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class WidgetSliders : Responses, IResponsive {

    // --- [STATE]

    private sealed record Row(Knob Knob, Slider Slider);

    private readonly IO<Seq<Knob>> _knobs;
    private Seq<Row> _rows;
    private Option<Row> _captured;

    public WidgetSliders(IO<Seq<Knob>> knobs) {
        this._knobs = knobs;
        LostFocus += (_, _) => _captured.Iter(row => Ended(row, Response.Release, new Edit<double>.Cancel()));
    }

    public Responses Responder => this;

    public float Height => Session.Run(Numbered, []).Count * StandardLayout.ParameterMinHeight;

    private IO<Seq<(Knob Knob, UiNumber Number)>> Numbered =>
        _knobs.Map(static found => found.Choose(static knob => knob.Number(knob.Value).Map(number => (knob, number))));

    // --- [DRAWING]

    public void Paint(Context context, Skin skin, RectangleF box) {
        _rows = Placed(Session.Run(Numbered, []));
        float height = box.Height / int.Max(_rows.Count, 1);
        _rows.Map((row, index) => (row.Slider, Bounds: new RectangleF(box.Left, box.Top + (index * height), box.Width, height))).Iter(laid => {
            laid.Slider.Bounds = laid.Bounds;
            laid.Slider.SlabThickness = skin.Shape.Thickness;
            laid.Slider.Draw(context);
        });
    }

    private Seq<Row> Placed(Seq<(Knob Knob, UiNumber Number)> numbered) =>
        toHashMap(_rows.Map(static row => (row.Knob.At, row.Slider))) switch {
            var prior => numbered.Map(held => Synced(held.Knob, held.Number, prior.Find(held.Knob.At).IfNone(() => new Slider(held.Number) { GripDisplay = GripShape.Knob, Format = "{6}" }))).Strict(),
        };

    private Row Synced(Knob knob, UiNumber number, Slider slider) {
        if (!_captured.Exists(held => ReferenceEquals(held.Slider, slider)) && !slider.Limits.EqualsFull(number))
            slider.SetLimits(number);
        slider.CustomFormatting = value => knob.Text(slider.Limits, value);
        return new Row(knob, slider);
    }

    // --- [RESPONSES]

    public override Response MouseDown(ResponseMouseArgs e) =>
        _rows.Find(row => row.Slider.Bounds.Contains(e.ContentLocation)).Match(
            Some: row => row.Slider.Responder.MouseDown(e) switch {
                Response.Capture => Captured(row),
                var response => response,
            },
            None: static () => Response.Ignored);

    public override Response MouseDrag(ResponseMouseArgs e) => Moved(row => row.Slider.Responder.MouseDrag(e));

    public override Response MouseWheel(ResponseMouseArgs e) => Moved(row => row.Slider.Responder.MouseWheel(e));

    public override Response MouseUp(ResponseMouseArgs e) =>
        _captured.Match(
            Some: row => Ended(row, row.Slider.Responder.MouseUp(e), new Edit<double>.Changed(Applies: true, row.Knob.Held(row.Slider.Limits.Value))),
            None: static () => Response.Ignored);

    public override Response KeyDown(Eto.Forms.KeyEventArgs e) =>
        _captured.Match(
            Some: row => e.Key is Eto.Forms.Keys.Escape ? Ended(row, row.Slider.Responder.KeyDown(e), new Edit<double>.Cancel()) : Moved(held => held.Slider.Responder.KeyDown(e)),
            None: static () => Response.Ignored);

    public override Response KeyUp(Eto.Forms.KeyEventArgs e) => _captured.Match(Some: row => row.Slider.Responder.KeyUp(e), None: static () => Response.Ignored);

    private Response Captured(Row row) {
        _captured = row;
        return Response.Capture;
    }

    private Response Moved(Func<Row, Response> forward) =>
        _captured.Match(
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
