using System.Globalization;
using System.Reflection;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Parts;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Controls;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Entry;
    public Option<Func<SKRect, IO<Option<T>>>> Pick { get; init; }
    public Option<Func<T, string>> Named { get; init; }

    // --- [DRAWING]

    public override View Drawn(Context context) {
        Option<Paths<T>> paths = Paths<T>.Derived;
        Func<T, string> named = Named.IfNone(() => paths.Map<Func<T, string>>(static held => held.Read).IfNone(static () => static value => Item<T>.Named(unit, value).Name));
        FileRules rules = Value.Domain switch {
            Domain<T>.File { Rules: var held } => held,
            Domain<T>.Any or Domain<T>.Measured or Domain<T>.Offered or Domain<T>.Text => new FileRules(typeof(T).IsAssignableTo(typeof(DirectoryInfo)) ? FileChoice.Folder : FileChoice.Open),
        };
        Option<Part> picker = Pick.Map<Part>(pick => new Part.Press(frame => pick(frame).Bind(picked => picked.Match(
                Some: value => Value.Write(EditPhase.Commit, value),
                None: static () => IO.pure(unit)))))
            || paths.Map<Part>(held => new Part.Browse(rules, Value.Value.Map(held.Read), chosen => IO.lift(held.Written(chosen)).Bind(value => Value.Write(EditPhase.Commit, value))));
        View shown = paths.Match(
            Some: held => new TextField(Controls.Form.Focused(Value, Value.Key, Value.Name,
                value => Some(Form == ControlForm.Path ? held.Read(value) : Path.GetFileName(Path.TrimEndingDirectorySeparator(held.Read(value)))),
                (_, typed) => held.Written(typed))),
            None: () => Value.Value.Map(value => (View)new View.Text(named(value)) { Role = TypeRole.Body, Layout = new() { MaxLines = 1, Truncation = Fraction.Half } }).IfNone(Reading.Dash));
        return new View.Stack(PhysicalAxis.Horizontal,
            Seq(shown with { Sizing = shown.Sizing with { Width = Sizing.Fill } })
            + picker.Filter(_ => Value.Settable).Map(part => (View)new View.Stack(PhysicalAxis.Horizontal, new View.Layers { Style = new(StyleRole.Overflow) }) {
                Style = new(StyleRole.Button),
                Behavior = Behavior.None with { Part = part },
                Spoken = Accessible.Derived with { Role = AccessRole.Button, Label = Value.Name },
            }).ToSeq()) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field) { States = Reading.Marks(Value) },
            Sizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Drop = paths.Filter(_ => Value.Settable).Map(held => new Drop((transfer, _, _) => (transfer switch {
                    Transfer.Files { Entries: [var entry, ..] } => held.Written(entry.FullName),
                    Transfer.Text { Value: var text } => held.Written(text.Trim()),
                    Transfer.Files files => Fault.Of(UIReason.Missing, files),
                    Transfer.Keys or Transfer.Color => Fault.Of(UIReason.Unfit, transfer),
                }).Map(value => Value.Write(EditPhase.Commit, value)))),
            },
            Spoken = Accessible.Derived with { Label = Value.Name, Help = Value.Help, Value = Value.Value.Map(value => (AccessValue)new AccessValue.Text(named(value))) },
        };
    }
}

internal sealed record Paths<T>(Func<T, string> Read, Func<string, Fin<T>> Written) where T : notnull {
    private static readonly Option<MethodInfo> s_factored = Optional(typeof(Paths<T>).GetMethod(nameof(Factored), BindingFlags.NonPublic | BindingFlags.Static));

    internal static Option<Paths<T>> Derived { get; } = Erased(typeof(T)).Map(static erased => new Paths<T>(
        value => erased.Read(value),
        path => erased.Written(path).Bind(static made => made is T typed ? FinSucc(typed) : Fault.Of(UIReason.Derived, made))));

    private static Option<(Func<object, string> Read, Func<string, Fin<object>> Written)> Erased(Type type)
        => type switch {
            var text when text == typeof(string) => Some((Read: (Func<object, string>)(static held => (string)held), Written: (Func<string, Fin<object>>)(static path => FinSucc<object>(path)))),
            var file when file == typeof(FileInfo) => Some((Read: (Func<object, string>)(static held => ((FileInfo)held).FullName), Written: (Func<string, Fin<object>>)(static path => Found(() => new FileInfo(path), path)))),
            var folder when folder == typeof(DirectoryInfo) => Some((Read: (Func<object, string>)(static held => ((DirectoryInfo)held).FullName), Written: (Func<string, Fin<object>>)(static path => Found(() => new DirectoryInfo(path), path)))),
            var wrapped when wrapped.IsAssignableTo(typeof(Thinktecture.IConvertible<string>)) && wrapped.IsAssignableTo(typeof(IObjectFactory<,,>).MakeGenericType(wrapped, typeof(string), typeof(ValidationError)))
                => s_factored.Bind(factored => factored.MakeGenericMethod(wrapped).Invoke(null, null) switch {
                    Func<string, Fin<object>> written => Some((Read: (Func<object, string>)(static held => ((Thinktecture.IConvertible<string>)held).ToValue()), Written: written)),
                    _ => None,
                }),
            _ => None,
        };

    private static Fin<object> Found(Func<FileSystemInfo> made, string path) => Try.lift(made).Run().Map(static object (held) => held).MapFail(error => Fault.Of(UIReason.Unreadable, path, inner: error));

    private static Func<string, Fin<object>> Factored<TValue>() where TValue : IObjectFactory<TValue, string, ValidationError>
        => static path => TValue.Validate(path, CultureInfo.InvariantCulture, out TValue? made) is null && made is not null ? FinSucc<object>(made) : Fault.Of(UIReason.Unreadable, path);
}
