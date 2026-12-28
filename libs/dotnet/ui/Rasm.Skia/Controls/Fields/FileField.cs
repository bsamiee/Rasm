using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FileField<T>(Bound<T> Value) : View.Component where T : notnull {
    public ControlKind Kind { get; init; } = ControlKind.Text;
    public Option<string> Placeholder { get; init; }
    public Option<Func<SKRect, IO<Option<T>>>> Pick { get; init; }

    public override View Build(BuildContext context)
        => Paths<T>.Derived.Map(paths => Framed(paths, Value.Formatted(context.Format).Culture)).IfNone(() => new Readout<T>(Value));

    private View Framed(Paths<T> paths, CultureInfo culture) {
        FileRules rules = Value.Domain is Domain<T>.File { Rules: var held } ? held
            : new FileRules(typeof(T).IsAssignableTo(typeof(DirectoryInfo)) ? FileChoice.Folder : FileChoice.Open);
        Seq<string> allowed = rules.Choice == FileChoice.Folder ? [] : rules.Kinds.Bind(static kind => kind.Extensions).Map(static ending => $".{ending.TrimStart('.')}").Strict();
        Interaction browse = Pick.Map<Interaction>(pick => new Interaction.Press(frame => pick(frame).Bind(picked => picked.Map(Write).IfNone(unitIO))))
            .IfNone(() => new Interaction.Browse(rules, Value.Value.Map(paths.Read), path => Admitted(path)
                .Match(Succ: Write, Fail: error => Value.Edited(new Edit<T>(EditPhase.Preview, _ => error)))));
        return TextField.Projected(Value, value => Kind == ControlKind.Path ? paths.Read(value) : Path.GetFileName(Path.TrimEndingDirectorySeparator(paths.Read(value))), InFolder) with {
            Placeholder = Placeholder,
            Actions = Value.Settable ? [Buttons.Pressable([new Layers { Style = StyleRole.Overflow }], Some(browse),
                Accessible.Derived with { Label = Readout.Words.Write(culture, "Value.Browse", ("field", Value.Name)) })
                with { Key = new Key.Named(nameof(Interaction.Browse)).Under(Value.Key) }] : [],
            Behavior = Behavior.None with {
                Drop = Value.Settable ? Some(new Drop((transfer, _, _) => (transfer switch {
                    DataTransfer.Files { Entries: [var entry, ..] } => Admitted(entry.FullName),
                    DataTransfer.Text { Value: var text } => Admitted(text.Trim()),
                    DataTransfer.Files files => Fault.Of(SkiaReason.Missing, files),
                    DataTransfer.Keys or DataTransfer.Color => Fault.Of(SkiaReason.Unfit, transfer),
                }).Map(Write))) : None,
            },
        };

        IO<Unit> Write(T value) => Value.Write(EditPhase.Commit, value);

        Fin<T> Admitted(string path)
            => Fault.Unless(path.Length > 0, SkiaReason.Missing, path)
                .Bind(_ => Fault.Unless(allowed.IsEmpty || allowed.Exists(ending => path.EndsWith(ending, StringComparison.OrdinalIgnoreCase)), SkiaReason.Unfit, path))
                .Bind(_ => paths.Written(path));

        Fin<T> InFolder(Option<T> value, string typed)
            => Admitted(value.Filter(_ => Kind != ControlKind.Path && typed.Length > 0)
                .Bind(current => Optional(Path.GetDirectoryName(Path.TrimEndingDirectorySeparator(paths.Read(current)))))
                .Map(folder => Path.Combine(folder, typed)).IfNone(typed));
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
