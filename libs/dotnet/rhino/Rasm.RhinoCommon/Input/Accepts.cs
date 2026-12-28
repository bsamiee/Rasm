using System.Runtime.CompilerServices;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Accepts<T> {
    public Option<NothingEntry<T>> Nothing { get; init; }
    public Option<IO<T>> Undo { get; init; }
    public Seq<AcceptedValue<T>> Values { get; init; }
    public Option<TimeoutEntry<T>> Timeout { get; init; }
    public Option<ChangedEntry<T>> Changed { get; init; }
    public Option<Func<object, IO<T>>> Message { get; init; }
    public Option<Func<Error, IO<T>>> Refused { get; init; }

    internal Seq<AcceptedValue<T>> Rows
        => Seq(
                Nothing.Map(entry => new AcceptedValue<T>(GetResult.Nothing, (getter, _) => IO.lift(() => {
                    getter.AcceptNothing(enable: true);
                    entry.Shown.Iter(shown => getter.SetCommandPromptDefault(LocalText.Of(shown).Local));
                }), (_, _) => entry.Then)),
                Undo.Map(then => new AcceptedValue<T>(GetResult.Undo, static (getter, _) => IO.lift(() => getter.AcceptUndo(enable: true)), (_, _) => then)),
                Timeout.Map(entry => new AcceptedValue<T>(GetResult.Timeout,
                    (getter, _) => IO.lift(Conversions.Whole(entry.Wait, NodaTime.Duration.FromMilliseconds(1))).Bind(milliseconds => IO.lift(() => getter.SetWaitDuration(milliseconds))),
                    (_, _) => entry.Then)))
            .Somes() + Values;

    internal Accepts<TOut> Bind<TOut>(Func<T, IO<TOut>> next)
        => new() {
            Nothing = Nothing.Map(entry => new NothingEntry<TOut>(entry.Shown, entry.Then.Bind(next))),
            Undo = Undo.Map(then => then.Bind(next)),
            Values = Values.Map(value => value.Bind(next)),
            Timeout = Timeout.Map(entry => new TimeoutEntry<TOut>(entry.Wait, entry.Then.Bind(next))),
            Changed = Changed.Map(entry => new ChangedEntry<TOut>(entry.Signal, entry.Then.Bind(next))),
            Message = Message.Map<Func<object, IO<TOut>>>(then => message => then(message).Bind(next)),
            Refused = Refused.Map<Func<Error, IO<TOut>>>(then => error => then(error).Bind(next)),
        };
}

public sealed record AcceptedValue<T> {
    public GetResult Result { get; }
    internal Func<GetBaseClass, RhinoDoc, IO<Unit>> Enable { get; }
    internal Func<GetBaseClass, RhinoDoc, IO<T>> Read { get; }

    internal AcceptedValue(GetResult result, Func<GetBaseClass, RhinoDoc, IO<Unit>> enable, Func<GetBaseClass, RhinoDoc, IO<T>> read) => (Result, Enable, Read) = (result, enable, read);

    internal AcceptedValue<TOut> Bind<TOut>(Func<T, IO<TOut>> next) => new(Result, Enable, (getter, doc) => Read(getter, doc).Bind(next));
}

public sealed record NothingEntry<T>(Option<string> Shown, IO<T> Then);

public sealed record TimeoutEntry<T>(NodaTime.Duration Wait, IO<T> Then);

public sealed record ChangedEntry<T>(HostEvent<Unit> Signal, IO<T> Then);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AcceptedValue {
    public static AcceptedValue<T> Of<T, TValue>(Domain<TValue> domain, Func<TValue, IO<T>> then, Option<TValue> @default = default) where TValue : notnull
        => (domain, then, @default) switch {
            (Domain<TValue>.Measured { Scale: var scale }, _, _) => new(
                GetResult.Number,
                (getter, doc) => IO.lift(() => {
                    getter.AcceptNumber(enable: true, acceptZero: scale.Nearest(0d).Refusal.IsNone);
                    return @default.Bind(Domain.Number).Iter(based => {
                        LengthUnit length = Viewports.Units(doc, Optional(doc.Views.ActiveView).Map(static view => view.ActiveViewport));
                        getter.SetDefaultNumber(scale.Notation.Shown(based, length));
                    });
                }),
                (getter, doc) => IO.lift(() => {
                    Space space = Viewports.SpaceIn((Optional(getter.View()) || Optional(doc.Views.ActiveView)).Map(static view => view.ActiveViewport));
                    return space.Read(doc).Bind(units => domain.Entered(@default, scale.Notation.Based(getter.Number(), units.Length), RhinoQuantities.Of(doc, space)));
                }).Bind(then)),
            (Domain<string> rule, Func<string, IO<T>> text, Option<string> seed) => Accepted(
                rule, GetResult.String, seed, static getter => getter.AcceptString(enable: true), static (getter, value) => getter.SetDefaultString(value),
                (getter, _) => IO.lift(() => rule.Entered(getter.StringResult())), text),
            (Domain<System.Drawing.Color> rule, Func<System.Drawing.Color, IO<T>> color, Option<System.Drawing.Color> seed) => Accepted(
                rule, GetResult.Color, seed, static getter => getter.AcceptColor(enable: true), static (getter, value) => getter.SetDefaultColor(value),
                static (getter, _) => IO.lift(getter.Color), color),
            (Domain<PointPick> rule, Func<PointPick, IO<T>> pick, Option<PointPick> seed) => Accepted(
                rule, GetResult.Point, seed, static getter => getter.AcceptPoint(enable: true), static (getter, value) => getter.SetDefaultPoint(value.Point),
                static (getter, doc) => getter is GetPoint point
                    ? IO.env.Bind(scope => PointPick.Of(point, doc, scope, None, None, new Guide()))
                    : IO.lift(() => Optional(getter.View()).Map(static view => view.ActiveViewport)).Map(viewport =>
                        new PointPick(getter.Point(), Viewports.Units(doc, viewport), viewport.Map(ViewFrame.Of)) {
                            GotDefault = getter.GotDefault(),
                            WindowPoint = getter.GotDefault() ? None : PointPick.Client(getter.Point2d()),
                        }), pick),
            (Domain<Point3d> rule, Func<Point3d, IO<T>> point, Option<Point3d> seed) => Accepted(
                rule, GetResult.Point, seed, static getter => getter.AcceptPoint(enable: true), static (getter, value) => getter.SetDefaultPoint(value),
                static (getter, _) => IO.lift(getter.Point), point),
            (Domain<TValue>.Any or Domain<TValue>.Offered or Domain<TValue>.Text or Domain<TValue>.File, _, _) => Unsupported<T, TValue>(),
        };

    private static AcceptedValue<T> Accepted<T, TValue>(
        Domain<TValue> domain, GetResult result, Option<TValue> seed, Action<GetBaseClass> enable, Action<GetBaseClass, TValue> set,
        Func<GetBaseClass, RhinoDoc, IO<TValue>> read, Func<TValue, IO<T>> then) where TValue : notnull
        => new(result,
            (getter, _) => IO.lift(() => {
                enable(getter);
                return seed.Iter(value => set(getter, value));
            }),
            (getter, doc) => read(getter, doc).Bind(value => IO.lift(() => domain.Admitted(value))).Bind(then));

    private static AcceptedValue<T> Unsupported<T, TValue>() {
        Error error = Fault.Of(RhinoReason.Mismatched, typeof(TValue));
        return new(GetResult.NoResult, (_, _) => IO.fail<Unit>(error), (_, _) => IO.fail<T>(error));
    }
}

internal static class PromptInput {
    extension(Domain<string> domain) {
        internal Fin<string> Entered(string value, [CallerMemberName] string subject = "")
            => domain switch {
                Domain<string>.Text text => new OptionGrammar.QuotedText(text.Rules).Matches(subject, value).Map(_ => value),
                Domain<string>.File { Rules: var rules } => Filed(rules, value, subject),
                Domain<string>.Any or Domain<string>.Measured or Domain<string>.Offered => domain.Admitted(value),
            };
    }

    private static Fin<string> Filed(FileRules rules, string value, string subject) {
        string path = rules.Kinds.Bind(static kind => kind.Extensions).Head
            .Filter(_ => rules.Choice == FileChoice.Save && Path.GetFileName(value).Length > 0 && !Path.HasExtension(value))
            .Map(extension => $"{value}.{extension.TrimStart('.')}").IfNone(value);
        return new OptionGrammar.FilePath(rules).Matches(subject, path).Map(_ => path);
    }

    extension<T>(Domain<T> domain) where T : notnull {
        internal Fin<T> Decoded(Option<T> current, double based)
            => (domain is Domain<T>.Measured { Scale.Notation: Notation.Number } && PromptOptions.Integral<T>() && !double.IsInteger(based)
                ? None
                : Domain.Numbered(current, based)).IfNone(() => Fault.Of(RhinoReason.Mismatched, (typeof(T), based)));

        internal Fin<T> Entered(Option<T> current, double based, QuantityFormat format) => domain.Decoded(current, based).Bind(value => domain.Admitted(value, format));
    }

    extension(Notation notation) {
        internal rhino_number_format Format
            => notation switch {
                Notation.Spatial { Power: 1 } => rhino_number_format.distance,
                Notation.Angle { Unit: UnitsNet.Units.AngleUnit.Radian } => rhino_number_format.radians,
                Notation.Angle { Unit: UnitsNet.Units.AngleUnit.Degree } => rhino_number_format.degrees,
                Notation.Spatial or Notation.Angle or Notation.Physical or Notation.Number or Notation.Time => rhino_number_format.general,
            };
    }
}
