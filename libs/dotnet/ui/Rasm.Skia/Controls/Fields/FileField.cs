using System.Globalization;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Parts;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FileField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlForm Form { get; init; } = ControlForm.Entry;
    public Option<Func<SKRect, IO<Option<T>>>> Pick { get; init; }
    public Option<Func<T, string>> Named { get; init; }

    public override View Drawn(Context context) {
        Option<Paths<T>> paths = Paths<T>.Derived;
        Func<T, string> named = Named.IfNone(() => paths.Map(static held => held.Read).IfNone(static () => static value => Item.Named(unit, value).Name));
        CultureInfo culture = Value.Formatted(context.Format).Culture;
        FileRules rules = Value.Domain switch {
            Domain<T>.File { Rules: var held } => held,
            Domain<T>.Any or Domain<T>.Measured or Domain<T>.Offered or Domain<T>.Text =>
                new FileRules(typeof(T).IsAssignableTo(typeof(DirectoryInfo)) ? FileChoice.Folder : FileChoice.Open),
        };
        Seq<string> allowed = rules.Choice == FileChoice.Folder
            ? []
            : rules.Kinds.Bind(static kind => kind.Extensions).Map(static ext => $".{ext.TrimStart('.')}").Strict();
        Fin<T> Admitted(Paths<T> held, string candidate)
            => Fault.Unless(candidate.Length > 0, SkiaReason.Missing, candidate)
                .Bind(_ => Fault.Unless(allowed.IsEmpty || allowed.Exists(ext => candidate.EndsWith(ext, StringComparison.OrdinalIgnoreCase)), SkiaReason.Unfit, candidate))
                .Bind(_ => held.Written(candidate));

        IO<Unit> Write(T value) => Value.Write(EditPhase.Commit, value);
        IO<Unit> Choose(Fin<T> value) => value.Match(Succ: Write, Fail: error => Value.Edited(new Edit<T>(EditPhase.Preview, _ => error)));
        Option<Part> picker = Pick.Map<Part>(pick => new Part.Press(frame => pick(frame).Bind(picked => picked.Map(Write).IfNone(unitIO))))
            || paths.Map<Part>(held => new Part.Browse(rules, Value.Value.Map(held.Read), chosen => Choose(Admitted(held, chosen))));
        View shown = paths.Match(
            Some: Entry,
            None: () => Value.Value.Map(value => (View)new Text(named(value)) { Role = TypeRole.Body, MaxLines = 1, Truncation = Fraction.Half }).IfNone(Bound.Blank));
        return Reading.Marked(new Flex(PhysicalAxis.Horizontal,
            Seq(shown with { BoxSizing = shown.BoxSizing with { Width = Sizing.Fill } })
            + picker.Filter(_ => Value.Settable).Map<View>(part => Forms.Form.Pressable([new Layers { Style = new(StyleRole.Overflow) }], Some(part),
                Accessible.Derived with { Label = Reading.Words.Write(culture, "Value.Browse", ("field", Value.Name)) }) with {
                Key = new Key.Named("Browse").Under(Value.Key),
            }).ToSeq()) {
            Align = UnitPoint.Center,
            Style = new(StyleRole.Field),
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Behavior = Behavior.None with {
                Drop = paths.Filter(_ => Value.Settable).Map(held => new Drop((transfer, _, _) => (transfer switch {
                    Transfer.Files { Entries: [var entry, ..] } => Admitted(held, entry.FullName),
                    Transfer.Text { Value: var text } => Admitted(held, text.Trim()),
                    Transfer.Files files => Fault.Of(SkiaReason.Missing, files),
                    Transfer.Keys or Transfer.Color => Fault.Of(SkiaReason.Unfit, transfer),
                }).Map(Write))),
            },
            Spoken = Accessible.Derived with { Value = Value.Value.Map(value => (AccessValue)new AccessValue.Text(named(value))) },
        }, Value);

        TextField Entry(Paths<T> path) {
            string Shown(T value) => Form == ControlForm.Path ? path.Read(value) : Path.GetFileName(Path.TrimEndingDirectorySeparator(path.Read(value)));
            Fin<T> InFolder(Option<T> value, string typed) => typed switch {
                [] => Fault.Of(SkiaReason.Missing, typed),
                var name => Admitted(path, value.Filter(_ => Form != ControlForm.Path)
                    .Bind(current => Optional(Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(path.Read(current)))))
                    .Map(folder => Path.Combine(folder, name)).IfNone(name)),
            };
            return TextField.Projected(Value, Shown, InFolder);
        }
    }
}

internal sealed record Paths<T>(Func<T, string> Read, Func<string, Fin<T>> Written) where T : notnull {
    internal static Option<Paths<T>> Derived { get; } = Seq<object>(
            new Paths<string>(static held => held, static path => path),
            new Paths<FileInfo>(static held => held.FullName, static path => Found(() => new FileInfo(path), path)),
            new Paths<DirectoryInfo>(static held => held.FullName, static path => Found(() => new DirectoryInfo(path), path)))
        .Choose(static held => held is Paths<T> typed ? Some(typed) : None)
        .Head || StateShape.Keys<T, string>().Map(static form => new Paths<T>(form.ToKey, form.FromKey));

    private static Fin<TPath> Found<TPath>(Func<TPath> made, string path) where TPath : FileSystemInfo => Try.lift(made).Run().MapFail(error => Fault.Of(SkiaReason.Unreadable, path, inner: error));
}
