using System.Buffers;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Mime;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Traversals;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Compute;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Reply(Uri Server, string Path, HttpStatusCode Status, bool Accepted, byte[] Body, Option<string> Timing) {
    internal Fin<JsonElement> Json => Body.Length is 0 ? Fault.Of(RhinoReason.Unfinished, (Server, Path)) : ComputeJson.Parsed(Body);

    internal Error Refusal
        => Fault.Of(
            Status switch {
                HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => RhinoReason.Declined,
                HttpStatusCode.NotFound => RhinoReason.Missing,
                HttpStatusCode.MethodNotAllowed or HttpStatusCode.UnsupportedMediaType => RhinoReason.Unsupported,
                HttpStatusCode.Conflict => RhinoReason.Taken,
                HttpStatusCode.BadRequest => RhinoReason.Invalid,
                HttpStatusCode.RequestTimeout or HttpStatusCode.BadGateway or HttpStatusCode.ServiceUnavailable or HttpStatusCode.GatewayTimeout => RhinoReason.Unavailable,
                _ => RhinoReason.Failed,
            },
            (Server, Path, Status),
            inner: Conversions.Present(Encoding.UTF8.GetString(Body).Trim()).Map(static detail => Error.New(detail)));

    internal Fin<T> Answer<T>() where T : notnull => Accepted ? Json.Bind(static json => ComputeJson.Read<T>(json)) : Refusal;
}

file sealed record VersionReply(Version Rhino, Version Compute, [property: JsonPropertyName("git_sha")] string? Commit = null);

file sealed record LanguageReply(string Name, bool Started = false);

file sealed record LanguagesReply(bool Enabled, string Runtime = "", string? DisabledReason = null, string? RuntimeError = null, LanguageReply[]? Languages = null);

file sealed record PoolReply(int[]? Shutdown = null, int[]? Spawned = null, int? Active = null);

file sealed record PurgeReply(long Purged);

[SmartEnum<string>]
public sealed partial class ChildPoolAction {
    public static readonly ChildPoolAction Fill = new("launch-children");
    public static readonly ChildPoolAction Launch = new("launch-child");
    public static readonly ChildPoolAction Shutdown = new("shutdown-children");
    public static readonly ChildPoolAction Recycle = new("recycle-children");
}

public sealed record ComputeRequirements {
    public Option<Version> RhinoMinimum { get; init; }

    public Option<Version> RhinoMaximum { get; init; }

    public Option<Version> ComputeMinimum { get; init; }

    public Seq<ScriptLanguage> Languages { get; init; }

    public Seq<string> RhinoPlugIns { get; init; }

    public Seq<string> GrasshopperPlugIns { get; init; }
}

[Description("A Rhino.Compute server, what it can do and the calls it runs. Each fact is read from the server when it is run")]
public sealed class ComputeServer(Uri endpoint) {
    private sealed record Answer(JsonElement Json, Option<string> Timing);

    private sealed record Post(int Index, Request Asked, byte[] Json, int Rhino, Option<string> Label);

    private const string Gzip = "gzip";

    private static readonly HttpClient s_client = new(new SocketsHttpHandler {
        AutomaticDecompression = DecompressionMethods.All,
        AllowAutoRedirect = false,
        ConnectTimeout = TimeSpan.FromSeconds(10),
        PooledConnectionLifetime = TimeSpan.FromMinutes(5),
    }) {
        Timeout = Timeout.InfiniteTimeSpan,
    };

    private readonly Atom<bool> _acceptsGzip = Atom(value: false);

    public Uri Endpoint { get; } = endpoint.AbsoluteUri.EndsWith('/') ? endpoint : new Uri($"{endpoint.AbsoluteUri}/");

    public Option<string> ApiKey { get; init; }

    [Description("Sends every request. Its Timeout holds for each one, and the default waits without a limit and traces as System.Net.Http")]
    public HttpClient Client { get; init; } = s_client;

    [Description("Compresses a body of at least this many bytes once the server has said that it reads gzip")]
    public Option<int> CompressAbove { get; init; }

    [Description("Requests sent at once in a batch. Unless stated, as many as the server has Rhino processes ready when the batch starts")]
    public Option<int> Requests { get; init; }

    // --- [RUNNING]

    public IO<T> Run<T>(ComputeCall<T> call) where T : notnull => Run(Seq(call)).Bind(static answers => IO.lift(answers[0]));

    [Description("Answers in the order of the calls, each with its own failure. It fails as a whole only when a delivery fails or the run is stopped")]
    public IO<Seq<Fin<T>>> Run<T>(
        Seq<ComputeCall<T>> calls,
        [Description("Calls of one function sent together. The server refuses a request as a whole, so a refused one is divided until the call at fault stands alone")] int callsPerRequest = 1,
        [Description("Runs once for each call as soon as it is answered, for several calls at once")] Func<int, Fin<T>, IO<Unit>>? answered = null) where T : notnull {
        Seq<ComputeCall<T>> asked = calls.Strict();
        return from valid in IO.lift(Fault.Unless(callsPerRequest > 0, RhinoReason.OutOfRange, callsPerRequest))
               let units = toSeq(asked.Map(static (call, index) => (Index: index, call.Asked))
                   .GroupBy(static row => (row.Asked.Address(several: false), row.Asked.RhinoVersion, row.Asked.Needs, row.Asked.Metadata))
                   .SelectMany(alike => alike.Chunk(alike.First().Asked.Joins ? callsPerRequest : 1))).Map(static unit => toSeq(unit)).Strict()
               from room in Requests.Match(
                   Some: static count => IO.pure(count),
                   None: () => units.Count > 1 ? ActiveChildren | @catch(static error => !error.IsCancellation, static _ => IO.pure(1)) : IO.pure(1))
               from scope in IO.env
               let known = new ConcurrentDictionary<ComputeRequirements, Lazy<Task<Unit>>>()
               let met = fun((ComputeRequirements wanted) => IO.liftAsync<Unit>(async () => {
                   Lazy<Task<Unit>> held = known.GetOrAdd(wanted, need => new Lazy<Task<Unit>>(() => Meets(need).RunAsync(scope).AsTask()));
                   try {
                       return await held.Value.ConfigureAwait(false);
                   } catch {
                       _ = known.TryRemove(new KeyValuePair<ComputeRequirements, Lazy<Task<Unit>>>(wanted, held));
                       throw;
                   }
               }))
               from rows in units.MapM(int.Max(room, 1), unit => Settled(unit, met).Bind(answers => answers.MapM(row => Delivered(row.Index, row.Held)).Uninterrupted))
               select toSeq(rows.Flatten().OrderBy(static row => row.Index)).Map(static row => row.Read).Strict();

        IO<(int Index, Fin<T> Read)> Delivered(int index, Fin<Answer> held) {
            Fin<T> read = held.Bind(answer => asked[index].Read(answer.Json, answer.Timing));
            return Optional(answered).Map(deliver => deliver(index, read)).IfNone(unitIO).Map(_ => (index, read));
        }
    }

    private IO<Seq<(int Index, Fin<Answer> Held)>> Settled(Seq<(int Index, Request Asked)> unit, Func<ComputeRequirements, IO<Unit>> met)
        => from posts in IO.lift(() => unit.Map(static row => (row.Index, Post: Posted(row.Index, row.Asked))).Strict())
           let ready = posts.Choose(static row => row.Post.ToOption()).Strict()
           let refused = posts.Choose(static row => row.Post.Match(Succ: static _ => Option<Fin<Answer>>.None, Fail: static error => Some<Fin<Answer>>(error)).Map(held => (row.Index, Held: held)))
           from held in ready.IsEmpty ? IO.pure(Seq<(int Index, Fin<Answer> Held)>()) : Sent(ready, met)
           select refused + held;

    private static Fin<Post> Posted(int index, Request asked)
        => from known in Fault.Unless(asked.RhinoVersion >= SerializationOptions.MinRhinoVersion, RhinoReason.OutOfRange, asked.RhinoVersion)
           from label in Labelled(asked.Metadata)
           from body in asked.Encode(asked.RhinoVersion, !asked.Shortens)
           select new Post(index, asked, body.Json, body.Rhino, label);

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

    private IO<Seq<(int Index, Fin<Answer> Held)>> Sent(Seq<Post> posts, Func<ComputeRequirements, IO<Unit>> met) {
        Request asked = posts[0].Asked;
        ComputeRequirements wanted = asked.Wanted(posts.Max(static post => post.Rhino));
        string address = asked.Address(posts.Count > 1);
        byte[] json = posts is [var only] ? only.Json : Joined(posts);
        return (from fit in met(wanted)
                from reply in Exchanged(HttpMethod.Post, address, json, posts[0].Label)
                select reply).Bind(reply => asked.Shortens && reply.Status is HttpStatusCode.BadRequest
                    ? IO.lift(() => asked.Encode(asked.RhinoVersion, arg2: true)).Bind(full => Exchanged(HttpMethod.Post, address, full.Json, posts[0].Label))
                    : IO.pure(reply)).Bind(whole => Divided(posts, whole, met))
            | @catch(static error => !error.IsCancellation, error => IO.pure(posts.Map(post => (post.Index, Fin.Fail<Answer>(error))).Strict()));
    }

    private IO<Seq<(int Index, Fin<Answer> Held)>> Divided(Seq<Post> posts, Reply reply, Func<ComputeRequirements, IO<Unit>> met)
        => (reply.Accepted ? reply.Json : reply.Refusal, posts) switch {
            (var answer, [var only]) => IO.pure(Seq((only.Index, answer.Map(json => new Answer(json, reply.Timing)).MapFail(error => only.Asked.Explained(reply).IfNone(error))))),
            (Fin<JsonElement>.Succ({ ValueKind: JsonValueKind.Array } answers), _) when answers.GetArrayLength() == posts.Count =>
                IO.pure(posts.Zip(toSeq(answers.EnumerateArray()), static (post, json) => (post.Index, (Fin<Answer>)new Answer(json, None))).Strict()),
            (Fin<JsonElement>.Fail(var refusal), _) when !reply.Accepted && !refusal.Only(RhinoReason.Invalid, RhinoReason.Failed) => IO.fail<Seq<(int Index, Fin<Answer> Held)>>(refusal),
            _ => from first in Sent(posts.Take(posts.Count / 2).Strict(), met)
                 from rest in Sent(posts.Skip(posts.Count / 2).Strict(), met)
                 select first + rest,
        };

    private static byte[] Joined(Seq<Post> posts) {
        ArrayBufferWriter<byte> body = new();
        using (Utf8JsonWriter writer = new(body)) {
            writer.WriteStartArray();
            _ = posts.Iter(post => writer.WriteRawValue(post.Json, skipInputValidation: true));
            writer.WriteEndArray();
        }

        return body.WrittenSpan.ToArray();
    }

    // --- [FACTS]

    [Description("Answered without starting Rhino, as are KeyAccepted, ActiveChildren and IdleSpan")]
    public IO<bool> Healthy => Exchanged(HttpMethod.Get, "healthcheck").Map(static reply => reply.Accepted);

    public IO<bool> KeyAccepted
        => Exchanged(HttpMethod.Get, "validate").Bind(static reply => IO.lift(
            reply.Status is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden ? false : reply.Accepted ? Fin.Succ(value: true) : reply.Refusal));

    public IO<int> ActiveChildren => Get<int>("activechildren");

    public IO<NodaTime.Duration> IdleSpan => Get<double>("idlespan").Map(static seconds => NodaTime.Duration.FromSeconds(seconds));

    public IO<(Version Rhino, Version Compute, Option<string> Commit)> Version
        => Get<VersionReply>("version").Map(static held => (held.Rhino, held.Compute, Conversions.Present(held.Commit)));

    public IO<NodaTime.Instant> Time => Get<DateTimeOffset>("servertime").Map(static time => NodaTime.Instant.FromDateTimeOffset(time));

    [Description("Plug-ins that do not come with Rhino, each with its version")]
    public IO<Map<string, string>> RhinoPlugIns => PlugIns("plugins/rhino/installed");

    public IO<Map<string, string>> GrasshopperPlugIns => PlugIns("plugins/gh/installed");

    [Description("Languages of scripts the server runs, each with whether it has started. A server with scripting turned off fails with its reason")]
    public IO<HashMap<ScriptLanguage, bool>> Scripting
        => Get<LanguagesReply>("script/languages").Bind(held => IO.lift(held switch {
            { Enabled: false, DisabledReason: var reason } => Fault.Of(RhinoReason.Unsupported, Endpoint, inner: Conversions.Present(reason).Map(static text => Error.New(text))),
            { Runtime: not "ready", RuntimeError: var reason } => Fault.Of(RhinoReason.Unavailable, Endpoint, inner: Conversions.Present(reason).Map(static text => Error.New(text))),
            { Languages: var languages } => Fin.Succ(toHashMap(toSeq(languages ?? [])
                .Choose(static language => ScriptLanguage.TryGet(language.Name, out ScriptLanguage? known) ? Some((known, language.Started)) : None))),
        }));

    [Description("Whether the server has the function or route of a call. An older Rhino lacks what a newer one added")]
    public IO<bool> Answers<T>(ComputeCall<T> call) where T : notnull => Exchanged(HttpMethod.Get, call.Asked.Path).Map(static reply => reply.Status is not HttpStatusCode.NotFound);

    [Description("Fails with everything the server lacks, and reads only the facts that are asked for")]
    public IO<Unit> Meets(ComputeRequirements wanted) {
        return Calls.Each(Seq(
                Checked((wanted.RhinoMinimum || wanted.RhinoMaximum || wanted.ComputeMinimum).IsSome, Version, held => [
                    Fault.Unless(wanted.RhinoMinimum.ForAll(bound => held.Rhino >= bound), RhinoReason.Mismatched, (Endpoint, nameof(wanted.RhinoMinimum), wanted.RhinoMinimum, held.Rhino)),
                    Fault.Unless(wanted.RhinoMaximum.ForAll(bound => held.Rhino <= bound), RhinoReason.Mismatched, (Endpoint, nameof(wanted.RhinoMaximum), wanted.RhinoMaximum, held.Rhino)),
                    Fault.Unless(wanted.ComputeMinimum.ForAll(bound => held.Compute >= bound), RhinoReason.Mismatched, (Endpoint, nameof(wanted.ComputeMinimum), wanted.ComputeMinimum, held.Compute)),
                ]),
                Checked(!wanted.Languages.IsEmpty, Scripting, held => wanted.Languages.Map(language => Fault.Unless(held.ContainsKey(language), RhinoReason.Unsupported, (Endpoint, language)))),
                Checked(!wanted.RhinoPlugIns.IsEmpty, RhinoPlugIns, held => Installed(wanted.RhinoPlugIns, held)),
                Checked(!wanted.GrasshopperPlugIns.IsEmpty, GrasshopperPlugIns, held => Installed(wanted.GrasshopperPlugIns, held))))
            .Map(static _ => unit);

        static IO<Unit> Checked<TFact>(bool asked, IO<TFact> fact, Func<TFact, Seq<Fin<Unit>>> checks)
            => asked ? fact.Bind(held => IO.lift(checks(held).Traverse(identity).As().Map(static _ => unit))) : unitIO;

        Seq<Fin<Unit>> Installed(Seq<string> names, Map<string, string> held)
            => names.Map(name => Fault.Unless(toSeq(held.Keys).Exists(key => string.Equals(key, name, StringComparison.OrdinalIgnoreCase)), RhinoReason.Missing, (Endpoint, name)));
    }

    // --- [MANAGEMENT]

    [Description("Starts or stops the Rhino processes of the server, all of them or the one at a port, and answers the ports it touched with how many are ready")]
    public IO<(Seq<int> Shutdown, Seq<int> Spawned, Option<int> Active)> Children(ChildPoolAction action, Option<int> port = default)
        => IO.lift(Fault.Unless(port.IsNone || action != ChildPoolAction.Fill, RhinoReason.Unsupported, (action, port)))
            .Bind(_ => Exchanged(HttpMethod.Post, action.Key + port.Map(static held => string.Create(CultureInfo.InvariantCulture, $"?port={held}")).IfNone("")))
            .Bind(static reply => IO.lift(reply.Answer<PoolReply>()))
            .Map(static held => (toSeq(held.Shutdown ?? []), toSeq(held.Spawned ?? []), Optional(held.Active)));

    [Description("Drops the solutions and downloads the server keeps, and answers how many")]
    public IO<long> PurgeCache => Exchanged(HttpMethod.Post, "cache/purge").Bind(static reply => IO.lift(reply.Answer<PurgeReply>())).Map(static held => held.Purged);

    // --- [TRANSPORT]

    private IO<T> Get<T>(string path) where T : notnull => Exchanged(HttpMethod.Get, path).Bind(static reply => IO.lift(reply.Answer<T>()));

    private IO<Map<string, string>> PlugIns(string path)
        => Get<Dictionary<string, string>>(path).Map(static installed => toMap(installed.Select(static plugIn => (plugIn.Key, plugIn.Value))));

    internal IO<Reply> Exchanged(HttpMethod method, string path, Option<byte[]> json = default, Option<string> label = default) {
        return IO.liftVAsync(env => ExchangeAsync(env.Token)).Bind(static reply => IO.lift(reply));

        async ValueTask<Fin<Reply>> ExchangeAsync(CancellationToken token) {
            try {
                using HttpRequestMessage request = new(method, new Uri(Endpoint, path)) { Content = json.Map(Content).ValueUnsafe() };
                _ = ApiKey.Iter(key => request.Headers.Add("RhinoComputeKey", key));
                _ = label.Iter(value => request.Headers.Add("Rhino-Compute-Metadata", value));
                using HttpResponseMessage response = await Client.SendAsync(request, token).ConfigureAwait(false);
                _ = _acceptsGzip.Swap(held => held || Header(response, "Accept-Encoding").Exists(static value => value.Contains(Gzip, StringComparison.OrdinalIgnoreCase)));
                return new Reply(Endpoint, path, response.StatusCode, response.IsSuccessStatusCode,
                    await response.Content.ReadAsByteArrayAsync(token).ConfigureAwait(false), Header(response, "Server-Timing"));
            } catch (HttpRequestException lost) {
                return Fault.Of(
                    lost.HttpRequestError is HttpRequestError.NameResolutionError or HttpRequestError.ConnectionError or HttpRequestError.SecureConnectionError
                        ? RhinoReason.Unavailable
                        : RhinoReason.Unfinished,
                    (Endpoint, path),
                    inner: Error.New(lost));
            } catch (OperationCanceledException late) when (!token.IsCancellationRequested && late.InnerException is TimeoutException) {
                return Errors.TimedOut;
            }
        }

        static Option<string> Header(HttpResponseMessage response, string name)
            => response.Headers.NonValidated.TryGetValues(name, out HeaderStringValues values) ? Some(values.ToString()) : None;
    }

    private HttpContent Content(byte[] json)
        => _acceptsGzip.Value && CompressAbove.Exists(floor => json.Length >= floor)
            ? new ByteArrayContent(Packed(json)) { Headers = { ContentType = new MediaTypeHeaderValue(MediaTypeNames.Application.Json), ContentEncoding = { Gzip } } }
            : new ByteArrayContent(json) { Headers = { ContentType = new MediaTypeHeaderValue(MediaTypeNames.Application.Json) } };

    private static byte[] Packed(byte[] json) {
        using MemoryStream sink = new();
        using (GZipStream gzip = new(sink, CompressionMode.Compress, leaveOpen: true))
            gzip.Write(json);
        return sink.ToArray();
    }
}
