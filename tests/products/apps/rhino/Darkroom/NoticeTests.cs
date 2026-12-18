using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Net.Mime;
using System.Text;
using Darkroom.Queue;
using Microsoft.AspNetCore.Builder;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Http.Features;
using Microsoft.Extensions.Logging;
using NodaTime;
using Rhino.Runtime.Notifications;
using SkiaSharp;
using Xunit;

namespace Darkroom.Tests;

public sealed class NoticeTests {
    [Fact]
    public async Task AttachingTheFirstPrintMovesTheTextToTheMessageHeaderAndLeavesTheJpegIntact() {
        WebApplicationBuilder builder = WebApplication.CreateSlimBuilder();
        builder.Logging.ClearProviders();
        builder.WebHost.ConfigureKestrel(static host => host.Listen(IPAddress.Loopback, 0));
        await using WebApplication server = builder.Build();
        ConcurrentQueue<(string Method, string? Target, IHeaderDictionary Headers, byte[] Body)> requests = new();
        server.Run(async context => {
            await using MemoryStream body = new();
            await context.Request.Body.CopyToAsync(body, context.RequestAborted);
            requests.Enqueue((context.Request.Method, context.Features.Get<IHttpRequestFeature>()?.RawTarget,
                new HeaderDictionary(context.Request.Headers.ToDictionary(StringComparer.OrdinalIgnoreCase)), body.ToArray()));
        });
        await server.StartAsync(TestContext.Current.CancellationToken);
        const string Topic = "Courtyard/A #2";
        NoticeSettings settings = new(new Uri(Assert.Single(server.Urls)), Some(Topic)) { Here = false };
        using SKBitmap swatch = new(3, 2);
        swatch.Erase(SKColors.OrangeRed);
        using SKData encoded = swatch.Encode(SKEncodedImageFormat.Jpeg, 87);
        ReadOnlyMemory<byte> bytes = encoded.ToArray();
        const string Filename = "Courtyard.jpg";
        QueueNotice.Complete finished = new(3, 3, 92, NodaTime.Duration.FromMinutes(8), [], None, None);

        _ = await RhinoHost.RunAsync(NoticeSender.Notify(settings, finished));
        _ = await RhinoHost.RunAsync(NoticeSender.Notify(settings, finished with { FirstPrint = Some((Filename, bytes)) }));

        Assert.Collection(requests,
            sent => {
                Assert.Equal(HttpMethods.Post, sent.Method);
                Assert.Equal(MediaTypeNames.Text.Plain, new ContentType(sent.Headers.ContentType.ToString()).MediaType);
                Assert.Equal("3 of 3 ready", Encoding.UTF8.GetString(sent.Body));
            },
            sent => {
                Assert.Equal(HttpMethods.Put, sent.Method);
                Assert.Equal(MediaTypeNames.Image.Jpeg, sent.Headers.ContentType.ToString());
                Assert.Equal(Filename, sent.Headers["Filename"].ToString());
                Assert.Equal("3 of 3 ready", sent.Headers["Message"].ToString());
                Assert.Equal(bytes.ToArray(), sent.Body);
            });
        Assert.All(requests, sent => {
            Assert.Equal("/Courtyard%2FA%20%232", sent.Target);
            Assert.Equal("default", sent.Headers["Priority"].ToString());
        });
    }

    [Fact]
    public void TheFinishClockCrossesMidnightInTheRecipientsZoneEvenAtQuarterHourOffsets()
        => Assert.All(Enumerable.Range(0, 24 * 60), static minute => {
            DateTimeOffset local = new DateTimeOffset(2026, 12, 31, 0, 0, 0, TimeSpan.FromMinutes(345)).AddMinutes(minute);
            string clock = DarkroomWords.FormatClock(Instant.FromDateTimeOffset(local),
                DateTimeZone.ForOffset(Offset.FromTimeSpan(local.Offset)), CultureInfo.GetCultureInfo("en-US"));

            Assert.Equal(TimeOnly.FromDateTime(local.DateTime), TimeOnly.ParseExact(clock, "HH:mm", CultureInfo.InvariantCulture));
        });

    [Fact]
    public void TheNoticeUsesViewCountsEvenForManyFramesAndNamesTheOmittedViewAndCause() {
        CultureInfo culture = CultureInfo.GetCultureInfo("en-US");
        QueueNotice.Complete all = new(13, 13, 827, NodaTime.Duration.FromHours(2), [], None, None);
        QueueNotice.Complete partial = all with { CompletedViews = 12, Skipped = [("L'été {5}", "Façade.exr")] };

        Assert.Equal(Notification.Severity.Info, all.Severity);
        Assert.Equal(Notification.Severity.Warning, partial.Severity);
        Assert.Equal("13 of 13 ready", all.Description(DateTimeZone.Utc, culture));
        Assert.Equal("12 of 13 ready. L'été {5} was left out. Façade.exr", partial.Description(DateTimeZone.Utc, culture));
    }

    [Fact]
    public void AStopIdentifiesTheFirstUnsavedViewAndTheSizeOfTheUnfinishedRun() {
        CultureInfo culture = CultureInfo.GetCultureInfo("en-US");
        QueueNotice.Stopped stop = new(17, 43, Some("North & West"));

        Assert.Equal("Stopped. 17 of 43 saved, Resume starts at North & West", stop.Description(DateTimeZone.Utc, culture));
        Assert.Equal("Stopped. 17 of 43 saved", (stop with { NextView = None }).Description(DateTimeZone.Utc, culture));
    }
}
