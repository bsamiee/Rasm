using Darkroom.Output;
using Rasm.Imaging.Effects;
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
        new(
            Row.Of(static (DarkroomState room) => room.Queue.Output.Folder),
            Row.Of(static (DarkroomState room) => room.Queue.Output.Stem),
            Row.Of(static (DarkroomState room) => room.Queue.Output.Overwrite),
            Row.Of(static (DarkroomState room) => room.Run.Names))];

    public static Command<DarkroomState> Export { get; } = Row.Run<DarkroomState>("Export", static room => FinSucc(
        from answer in DarkroomPanel.Asked(room.Document, new Question<OutputExport>(
            "Export", new OutputExport.Lut(new EffectLut()), Group.Derived<OutputExport>()) {
            Accept = Some("Export"),
        })
        from ran in answer.Traverse(export => export.Run(room.Document)).As()
        select unit));
}
