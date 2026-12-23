using System.Collections.Concurrent;
using System.Net;
using Amazon.Runtime;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.Extensions.Logging;
using Xunit;

namespace Rasm.S3.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class RefusalServer : IAsyncLifetime {
    private readonly WebApplication _host;
    private readonly ConcurrentDictionary<string, byte> _created = new(StringComparer.Ordinal);

    public ConcurrentQueue<string> Replacements { get; } = new();
    public ConcurrentQueue<string> WritesForIgnoredConditions { get; } = new();

    public RefusalServer() {
        WebApplicationBuilder builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.UseKestrel(options => options.Listen(IPAddress.Loopback, 0));
        _host = builder.Build();
        _host.MapPut("/conflicts/{code}", static (string code) =>
            Results.Text($"<Error><Code>{code}</Code></Error>", "application/xml", statusCode: StatusCodes.Status409Conflict));
        _host.MapMethods("/conflicts/{code}", [HttpMethods.Head], static (string code) => Results.StatusCode(StatusCodes.Status403Forbidden));
        _host.MapPut("/partial/{**key}", (string key, HttpContext context) =>
            context.Request.Headers.IfNoneMatch.Count > 0 && !_created.TryAdd(key, 0)
                ? Results.StatusCode(StatusCodes.Status412PreconditionFailed)
                : Accepted(context, key, Replacements));
        _host.MapPut("/ignored/{**key}", (string key, HttpContext context) => Accepted(context, key, WritesForIgnoredConditions));
        _host.MapDelete("/partial/{**key}", (string key) => {
            Replacements.Enqueue(key);
            return Results.NoContent();
        });
        _host.MapDelete("/ignored/{**key}", static (string key) => Results.NoContent());
        _host.MapGet("/ignored/{**key}", static (string key) => Results.NotFound());
        _host.MapMethods("/ignored/{**key}", [HttpMethods.Head], static (string key) => Results.NotFound());
        _host.MapMethods("/{bucket}/{**key}", [HttpMethods.Head], static (string bucket, string key, HttpContext context) => {
            context.Response.Headers.ETag = "\"1\"";
            context.Response.Headers.LastModified = DateTimeOffset.UnixEpoch.ToString("R", System.Globalization.CultureInfo.InvariantCulture);
            context.Response.ContentLength = 0;
            return Results.Ok();
        });
        _host.MapPost("/bulk", static () => Results.Text("""
            <DeleteResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
              <Error><Key>gone</Key><Code>NoSuchKey</Code><Message>gone</Message></Error>
              <Error><Key>locked</Key><Code>AccessDenied</Code><Message>locked</Message></Error>
              <Error><Key>busy</Key><Code>SlowDown</Code><Message>busy</Message></Error>
            </DeleteResult>
            """, "application/xml"));
    }

    public S3Address Address(string bucket)
        => new(new Uri(_host.Urls.Single()), bucket, "us-east-1", Some<AWSCredentials>(new BasicAWSCredentials("client", "secret"))) {
            Conditions = Some(bucket switch {
                "partial" => S3Conditions.PutAbsent,
                "conflicts" => S3Conditions.PutAbsent | S3Conditions.PutMatching,
                _ => S3Conditions.None,
            }),
        };

    public async ValueTask InitializeAsync() => await _host.StartAsync(TestContext.Current.CancellationToken);

    public ValueTask DisposeAsync() => _host.DisposeAsync();

    private static IResult Accepted(HttpContext context, string key, ConcurrentQueue<string> writes) {
        writes.Enqueue(key);
        context.Response.Headers.ETag = "\"1\"";
        return Results.Ok();
    }
}
