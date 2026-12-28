using System.Buffers;
using System.ComponentModel;
using System.IO.Hashing;
using System.Net;
using System.Text;
using System.Text.Json;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Keeps answers between runs under a key of what was asked. A run finds what an earlier one saved, in this process or another, and asks for the rest")]
public sealed record AnswerStore(Func<string, IO<Option<JsonElement>>> Find, Func<string, JsonElement, IO<Unit>> Save);

[Description("Rhino.Compute servers that share work. Each call goes to a free server that can answer it, and on to the next when that one cannot")]
public sealed class ComputeServers(params Seq<ComputeServer> servers) {
    private sealed record Answer(JsonElement Json, Option<string> Timing);

    private sealed record Post(int Index, Request Asked, byte[] Json, int Rhino, Option<string> Label, string Key);

    private sealed record Load(HashMap<ComputeServer, int> Room) {
        internal HashMap<ComputeServer, int> Running { get; init; }

        internal HashSet<ComputeServer> Silent { get; init; }

        internal HashMap<(ComputeServer Server, ComputeRequirements Wanted, string Path), Option<Error>> Known { get; init; }

        internal Option<ComputeServer> Taken { get; init; }

        internal Load Taking(Seq<ComputeServer> able) {
            Option<ComputeServer> taken = toSeq(able.OrderBy(server => Silent.Contains(server)).ThenBy(server => (double)Running.Find(server).IfNone(0) / Room[server])).Head;
            return this with { Taken = taken, Running = taken.Fold(Running, static (held, server) => held.AddOrUpdate(server, static count => count + 1, 1)) };
        }
    }

    public Seq<ComputeServer> Servers { get; } = toSeq(servers.Distinct()).Strict();

    // --- [RUNNING]

    public IO<T> Run<T>(ComputeCall<T> call) where T : notnull => Run(Seq(call)).Bind(static answers => IO.lift(answers[0]));

    [Description("Answers in the order of the calls, each with its own failure. It fails as a whole only when the store or a delivery fails, or the run is stopped")]
    public IO<Seq<Fin<T>>> Run<T>(
        Seq<ComputeCall<T>> calls,
        [Description("Calls of one function sent together. The server refuses a request as a whole, so a refused one is divided until the call at fault stands alone")] int callsPerRequest = 1,
        Option<AnswerStore> store = default,
        [Description("Runs once for each call as soon as it is answered and saved, for several calls at once")] Func<int, Fin<T>, IO<Unit>>? answered = null) where T : notnull {
        Seq<ComputeCall<T>> asked = calls.Strict();
        return from valid in IO.lift(Fault.Unless(callsPerRequest > 0, RhinoReason.OutOfRange, callsPerRequest))
               let units = toSeq(asked.Map(static (call, index) => (Index: index, call.Asked))
                   .GroupBy(static row => (row.Asked.Address(several: false), row.Asked.RhinoVersion, row.Asked.Needs, row.Asked.Metadata))
                   .SelectMany(alike => alike.Chunk(alike.First().Asked.Joins ? callsPerRequest : 1))).Map(static unit => toSeq(unit)).Strict()
               from room in Servers.MapM(int.Max(Servers.Count, 1), server => server.Requests.Match(
                       Some: static count => IO.pure(count),
                       None: () => units.Count > 1 ? server.ActiveChildren | @catch(static error => !error.IsCancellation, static _ => IO.pure(1)) : IO.pure(1))
                   .Map(count => (server, int.Max(count, 1))))
               from load in atomIO(new Load(toHashMap(room)))
               from rows in units.MapM(int.Max(room.Sum(static held => held.Item2), 1), unit => Settled(load, unit, store, Delivered))
               select toSeq(rows.Flatten().OrderBy(static row => row.Index)).Map(static row => row.Read).Strict();

        IO<(int Index, Fin<T> Read)> Delivered(int index, Fin<Answer> held) {
            Fin<T> read = held.Bind(answer => asked[index].Read(answer.Json, answer.Timing));
            return Optional(answered).Map(deliver => deliver(index, read)).IfNone(unitIO).Map(_ => (index, read));
        }
    }

    private IO<Seq<TRow>> Settled<TRow>(Atom<Load> load, Seq<(int Index, Request Asked)> unit, Option<AnswerStore> store, Func<int, Fin<Answer>, IO<TRow>> delivered) {
        return from posts in IO.lift(() => unit.Map(row => (row.Index, Post: Posted(row.Index, row.Asked, store.IsSome))).Strict())
               from known in posts.MapM(row => row.Post.Match(
                   Succ: post => store.Match(Some: held => held.Find(post.Key), None: static () => IO.pure(Option<JsonElement>.None))
                       .Map(found => (row.Index, Left: found.IsNone ? Some(post) : None, Held: found.Map(static json => (Fin<Answer>)new Answer(json, None)))),
                   Fail: error => IO.pure((row.Index, Left: Option<Post>.None, Held: Some<Fin<Answer>>(error)))))
               let left = known.Choose(static row => row.Left).Strict()
               from asked in left.IsEmpty ? IO.pure(Seq<(int Index, Fin<Answer> Held)>()) : Asked(load, left, Servers, [])
               let keys = toHashMap(left.Map(static post => (post.Index, post.Key)))
               let settled = known.Choose(static row => row.Held.Map(held => (row.Index, Held: held))).Strict()
               from saved in (asked.MapM(row => (store, row.Held.ToOption()).Apply((held, answer) => held.Save(keys[row.Index], answer.Json)).As().IfNone(unitIO))
                   >> (settled + asked).MapM(row => delivered(row.Index, row.Held))).Uninterrupted
               select saved;
    }

    private static Fin<Post> Posted(int index, Request asked, bool keyed)
        => from known in Fault.Unless(asked.RhinoVersion >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, asked.RhinoVersion)
           from label in Labelled(asked.Metadata)
           from body in asked.Encode(asked.RhinoVersion, !asked.Shortens)
           select new Post(index, asked, body.Json, body.Rhino, label,
               keyed ? Convert.ToHexStringLower(XxHash128.Hash([.. Encoding.UTF8.GetBytes(asked.Address(several: false)), .. body.Json])) : "");

    private static Fin<Option<string>> Labelled(Map<string, object> metadata) {
        const int MostNames = 16;
        const int LongestName = 40;
        const int LongestText = 500;
        const int LongestHeader = 4096;
        return metadata.IsEmpty
            ? Option<string>.None
            : from known in Fault.Unless(
                  metadata.Count <= MostNames
                      && metadata.Pairs.All(static held => held.Key.Length is > 0 and <= LongestName && held.Value is string { Length: <= LongestText } or bool or int or long or double),
                  RhinoReason.Unsupported, metadata)
              from json in ComputeJson.Written(metadata.Pairs.ToDictionary(static held => held.Key, static held => held.Value, StringComparer.Ordinal), ComputeJson.ServerVersion)
              from fits in Fault.Unless(json.Length <= LongestHeader, RhinoReason.OutOfRange, (json.Length, LongestHeader))
              select Some(Encoding.UTF8.GetString(json));
    }

    // --- [ASKING]

    private IO<Seq<(int Index, Fin<Answer> Held)>> Asked(Atom<Load> load, Seq<Post> posts, Seq<ComputeServer> able, Seq<Error> causes)
        => load.SwapIO(held => held.Taking(able)).Bind(held => held.Taken.Match(
            Some: server => (Reached(load, server, posts).Ensuring(load.SwapIO(now => now with { Running = now.Running.SetItem(server, static count => count - 1) }))
                    .Bind(reply => Judged(load, posts, reply)))
                | @catch(static error => !error.IsCancellation, cause => Asked(load, posts, able.Filter(other => !ReferenceEquals(other, server)).Strict(), causes + cause)),
            None: () => IO.pure(posts.Map(post => (post.Index, (Fin<Answer>)(causes.IsEmpty ? Fault.Of(RhinoReason.Unavailable, post.Asked.Path) : Error.Many(causes)))).Strict())));

    private static IO<Reply> Reached(Atom<Load> load, ComputeServer server, Seq<Post> posts) {
        Request asked = posts[0].Asked;
        ComputeRequirements wanted = asked.Wanted(posts.Max(static post => post.Rhino));
        (ComputeServer, ComputeRequirements, string) key = (server, wanted, asked.Path);
        byte[] json = posts is [var only] ? only.Json : Joined(posts);
        return (from held in load.ValueIO
                from met in held.Known.Find(key).Match(Some: static known => known.Match(Some: IO.fail<Unit>, None: static () => unitIO), None: () => server.Meets(wanted))
                from reply in Sent(json)
                from whole in asked.Shortens && reply.Status is HttpStatusCode.BadRequest
                    ? IO.lift(() => asked.Encode(asked.RhinoVersion, true)).Bind(full => Sent(full.Json))
                    : IO.pure(reply)
                from fit in IO.lift(whole.AskedElsewhere && !(asked.Language.IsSome && whole.Begun) ? Fin.Fail<Unit>(whole.Refusal) : unit)
                from kept in load.SwapIO(now => now with { Silent = now.Silent.Remove(server), Known = now.Known.AddOrUpdate(key, None) })
                select whole)
            | @catch(static error => !error.IsCancellation, error => load.SwapIO(now => Passing(error)
                    ? now with { Silent = now.Silent.TryAdd(server) }
                    : now with { Known = now.Known.AddOrUpdate(key, Some(error)) })
                .Bind(_ => IO.fail<Reply>(error)));

        IO<Reply> Sent(byte[] body) {
            string address = asked.Address(posts.Count > 1);
            return server.Exchanged(HttpMethod.Post, address, body, posts[0].Label)
                | @catch(error => asked.Language.IsSome && (error.Is(Errors.TimedOut) || error.HasReason(RhinoReason.Unfinished)),
                    error => IO.pure(new Reply(server.Endpoint, address, default, Accepted: false, [], None) { Lost = error }));
        }

        static bool Passing(Error error) => error.Is(Errors.TimedOut) || error.HasReason(RhinoReason.Unavailable) || error.HasReason(RhinoReason.Unfinished);
    }

    private static byte[] Joined(Seq<Post> posts) {
        ArrayBufferWriter<byte> body = new();
        using (Utf8JsonWriter writer = new(body)) {
            writer.WriteStartArray();
            _ = posts.Iter(post => writer.WriteRawValue(post.Json, skipInputValidation: true));
            writer.WriteEndArray();
        }

        return body.WrittenSpan.ToArray();
    }

    private IO<Seq<(int Index, Fin<Answer> Held)>> Judged(Atom<Load> load, Seq<Post> posts, Reply reply)
        => (reply.Accepted ? reply.Json : reply.Refusal, posts) switch {
            (var answer, [var only]) => IO.pure(Seq((only.Index, answer.Map(json => new Answer(json, reply.Timing)).MapFail(error => only.Asked.Explained(reply).IfNone(error))))),
            (Fin<JsonElement>.Succ({ ValueKind: JsonValueKind.Array } answers), _) when answers.GetArrayLength() == posts.Count =>
                IO.pure(posts.Zip(toSeq(answers.EnumerateArray()), static (post, json) => (post.Index, (Fin<Answer>)new Answer(json, None))).Strict()),
            _ => from first in Asked(load, posts.Take(posts.Count / 2).Strict(), Servers, [])
                 from rest in Asked(load, posts.Skip(posts.Count / 2).Strict(), Servers, [])
                 select first + rest,
        };
}
