using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DriverField<T>(Bound<Driven<T>> Value) : View.Component where T : notnull {
    public Func<Bound<T>, View> Editor { get; init; } = static bound => new FieldControls().Build(bound, None, None);
    public ControlKind Kind { get; init; } = ControlKind.Bar;
    public Option<Bound<Selection>> Chosen { get; init; }

    public override View Drawn(Context context) {
        Option<Following<T>> following = Value.Value.Bind(static held => held.Following);
        Seq<Driver> offered = Value.Domain.Drivers;
        Seq<Driver> drivers = offered + following.Map(static held => held.Driver).Filter(key => !offered.Exists(driver => driver.Key == key))
            .Map(static key => new Driver(key, key is Key.Named { Name: var name } ? name : key.Identifier)).ToSeq();
        View body = (from held in following from driver in drivers.Find(driver => driver.Key == held.Driver) select Answering(held, driver, Value.Formatted(context.Format)))
            .IfNone(() => Editor(Value.Number));
        return new Flex(PhysicalAxis.Horizontal, Seq(body.Stretched(PhysicalAxis.Horizontal)) + (Value.Settable && !drivers.IsEmpty ? Seq<View>(Source(drivers, context)) : [])) {
            Gap = Gap.Row,
            Align = UnitPoint.Leading,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }.Showing(Value);
    }

    private ChoiceField<Option<Key>> Source(Seq<Driver> drivers, Context context) {
        Domain<T> domain = Value.Domain.Inner;
        Bound<Option<Key>> source = Value.Focused(static held => Some(held.Following.Map(static following => following.Driver)), (held, chosen) => chosen.Match(
            Some: key => drivers.Find(driver => driver.Key == key).Map(driver => held.Follow(driver, domain)).IfNone(() => held.Follow(key)),
            None: () => held.Hold())) with {
            Key = new Key.Named(nameof(Driver)).Under(Value.Key),
        };
        string number = Readout.Words.Write(context.Format.Culture, "Driver.Number");
        return new(new Chosen<Option<Key>>.One(source)) {
            Kind = ControlKind.Menu,
            Offered = Option<Key>.None.Cons(drivers.Map(static driver => Some(driver.Key))),
            Identity = Some<Func<Option<Key>, Key>>(static chosen => chosen.IfNone(static () => new Key.Slot(nameof(Driven<T>.Value)))),
            Face = chosen => chosen.Bind(key => drivers.Find(driver => driver.Key == key)).Map(static driver => new Item<Option<Key>>(driver.Name) { Section = driver.Section, Note = driver.Help })
                .IfNone(() => new Item<Option<Key>>(number)),
        };
    }

    private View Answering(Following<T> held, Driver driver, QuantityFormat format) {
        bool valued = held.Response.Measure == ResponseMeasure.Value;
        Scale along = valued ? driver.Scale with { Usual = driver.Reach } : Scale.Percent;
        Seq<View> tools = driver.Distribution.IsSome && Value.Settable ? Seq<View>(new ChoiceField<ResponseMeasure>(new Chosen<ResponseMeasure>.One(
            Value.Focused(static driven => driven.Following.Map(static following => following.Response.Measure), (driven, measure) => driven.Measured(driver, measure)) with {
                Key = new Key.Named(nameof(ResponseMeasure)).Under(Value.Key),
                Name = Readout.Words.Write(format.Culture, "Curve.Measure"),
            }))) : [];
        return Value.Response.Curve.Map<View>(curve => new CurveEditor(curve) {
            Kind = Kind,
            Along = along,
            Up = Value.Domain.Inner.EffectiveScale,
            AlongName = driver.Name,
            UpName = Value.Name,
            Distribution = valued ? driver.Distribution : None,
            Blends = Response<T>.Blends,
            Tools = tools,
            Chosen = Chosen,
        }).IfNone(() => new ResponseTrack<T>(Value.Response, along) { Editor = Editor, Tools = tools, Chosen = Chosen });
    }
}

public sealed record ResponseTrack<T>(Bound<Response<T>> Value, Scale Along) : View.Component where T : notnull {
    public Func<Bound<T>, View> Editor { get; init; } = static bound => new FieldControls().Build(bound, None, None);
    public int Samples { get; init; } = 33;
    public Seq<View> Tools { get; init; }
    public Option<Bound<Selection>> Chosen { get; init; }

    public override View Drawn(Context context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Scale along = Along.Over(Value.Value.Map(static held => held.Knots.Map(static knot => knot.At)).IfNone([]));
        View track = Value.Value.Map(held => new Interaction.Drag<Response<T>>(Value, Grips.Knots<T>(PhysicalAxis.Horizontal, along)) {
            Chosen = Chosen,
            Face = (key, _) => Stopped(held, key, along, format),
        }.Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), Painted(held, along))).IfNone(Bound.Blank).Grown();
        Seq<View> tools = Value.Settable && Response<T>.Blends.Count > 1
            ? Seq<View>(new ChoiceField<ResponseBlend>(new Chosen<ResponseBlend>.One(Value.Focused(static held => Some(held.Blend), static (held, blend) => held with { Blend = blend },
                new Domain<ResponseBlend>.Offered(Response<T>.Blends)) with {
                Key = new Key.Named(nameof(Response<T>.Blend)).Under(Value.Key),
                Name = Readout.Words.Write(format.Culture, "Curve.Blend"),
            })) { Kind = ControlKind.Menu }) + Tools
            : Tools;
        return new Flex(PhysicalAxis.Horizontal, track.Cons(tools)) {
            Gap = Gap.Row,
            Style = StyleRole.Field,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }.Showing(Value);
    }

    private View Stopped(Response<T> response, Key key, Scale along, QuantityFormat format) {
        View marker = new Layers {
            Style = StyleRole.Stop,
            Spoken = (Accessible.Derived with {
                Role = AccessRole.Handle,
                Value = response.Knots.At(key).Map<AccessValue>(knot => new AccessValue.Text(
                    format.Culture.TextInfo.Listed([format.Write(along.Notation, knot.At), new Domain<T>.Any().Written(format, knot.Value)]))),
            }).Describing(Value),
        };
        return Value.Settable ? new Opening(marker, () => Editor(Value.Focused(
            held => held.Knots.At(key).Map(static knot => knot.Value),
            (held, value) => held with { Knots = held.Knots.Map((knot, index) => Grips.Keyed(index) == key ? knot with { Value = value } : knot) }) with {
            Key = key.Under(Value.Key),
        })) { Trigger = new Trigger.Secondary() } : marker;
    }

    private View Painted(Response<T> response, Scale along)
        => (response, response.Knots) switch {
            (_, []) => Bound.Blank,
            (Response<Unicolour> colors, _) => ColorPicker.Patched(new Paint.Gradient(Ramped(colors, along), new GradientShape.Linear(0f))),
            (_, var knots) => new SegmentTrack(knots.Map(static (knot, index) => new TrackSegment(Grips.Keyed(index), Item.Of(knot.Value).Name, 1f))) {
                Boundaries = Some(0f.Cons(knots.Tail.Map(knot => (float)along.Share(knot.At))).Add(1f)),
                ShowCaptions = false,
            },
        };

    private ColorRamp Ramped(Response<Unicolour> colors, Scale along)
        => colors.Blend == ResponseBlend.Step
            ? new ColorRamp.Stepped(colors.Knots.Map(knot => new RampStop(knot.Value, along.Share(knot.At))))
            : new ColorRamp.Smooth(Fraction.Partition(Samples).Choose(at => colors.At(along.AtShare((float)at)).Map(color => new RampStop(color, at)))) { Space = ColourSpace.RgbLinear };
}
