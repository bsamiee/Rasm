using Darkroom.Output;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rasm.UI.Interfaces;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class OutputRows {
    public static Seq<Group<DarkroomState>> Groups { get; } = [
        new(Row.Each(static (DarkroomState room) => room.Queue.Output.Targets) with {
            Added = Some<Command<DarkroomState>>(Row.Choose("Add file", static (DarkroomState _) => OutputTarget.Offered,
                static (room, target) => room with { Queue = room.Queue with { Output = room.Queue.Output.Added(target) } })),
            Face = static (room, target) => Item.Named(room, target) with {
                Body = Group.Derived<OutputTarget>().Map(static group => group with { Arrangement = new Arrangement.Line() }),
            },
        }),
        new(Row.Each(static (DarkroomState room) => room.Queue.Output.Naming) with {
            Added = Some<Command<DarkroomState>>(Row.Choose("Add name part", static (DarkroomState room) => toSeq(NameField.Items).Filter(field => !room.Queue.Output.Naming.Exists(held => held == field)),
                static (room, field) => room with { Queue = room.Queue with { Output = room.Queue.Output with { Naming = room.Queue.Output.Naming.Add(field) } } })),
        }),
        new(
            Row.Of(static (DarkroomState room) => room.Queue.Output.Folder),
            Row.Of(static (DarkroomState room) => room.Queue.Output.Stem),
            Row.Of(static (DarkroomState room) => room.Queue.Output.Overwrite),
            Row.Of(static (DarkroomState room) => room.Run.Names))];

    public static Command<DarkroomState> Export { get; } = Row.Run<DarkroomState>("Export", static room =>
        from answer in DarkroomPanel.Asked(room.Document, new Question<OutputExport>(
            "Export", new OutputExport.Lut(new EffectLut()), Group.Derived<OutputExport>()) {
            Accept = Some("Export"),
        })
        from ran in answer.Traverse(export => export.Run(room.Document)).As()
        select unit);

    public static Command<DarkroomState> Marked { get; } = Row.Run<DarkroomState>("Export marked", static room =>
        from delivered in room.Queue.Output.Delivered(room.Document, room.Stack, room.Queue.Entries.Filter(entry => room.View.Marked.Contains(entry.Id)))
        from shown in DarkroomPanel.Interface.Show(room.Document)
        from told in delivered.MapM(row => shown.Session.Tell(new Toast(row.Written.Match(
            Succ: files => LocalText.Of("{0}: {1} files exported", row.Print.Label, files.Count).Local,
            Fail: error => LocalText.Of("{0} was not exported: {1}", row.Print.Label, error.Message).Local))))
        select unit) with {
        Shown = static room => !room.View.Marked.IsEmpty,
    };
}
