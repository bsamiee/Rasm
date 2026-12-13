package server;

import module java.base;

import ghidra.util.exception.CancelledException;
import ghidra.util.task.CancelledListener;
import ghidra.util.task.TaskMonitor;

import headless.Result;

import org.apache.commons.io.IOUtils;
import org.apache.commons.io.function.Uncheck;
import org.apache.commons.io.input.BoundedInputStream;

// --- [SERVICES] ------------------------------------------------------------------------

public record Server(Path socket, Function<Message.Run, Reply> handler, Consumer<String> log) {
    private static final int REQUEST_BYTES = 64 * 1024;
    private static final int BACKLOG = 32;
    private static final Duration TRANSFER = Duration.ofSeconds(5);

    sealed interface Event {
        record Received(SocketChannel channel, Result<Message> message) implements Event {}

        record Closed(IOException cause) implements Event {}

        record Cancelled() implements Event {}
    }

    // --- [LISTENING]

    public void listen(TaskMonitor monitor) throws IOException, CancelledException {
        Files.deleteIfExists(socket);
        BlockingQueue<Event> events = new LinkedBlockingQueue<>();
        CancelledListener cancelled = () -> events.add(new Event.Cancelled());
        monitor.addCancelledListener(cancelled);
        try (ExecutorService transfers = Executors.newVirtualThreadPerTaskExecutor();
                ServerSocketChannel server =
                        ServerSocketChannel.open(StandardProtocolFamily.UNIX)) {
            server.bind(UnixDomainSocketAddress.of(socket), BACKLOG);
            log.accept(
                    "Listening on %s, process %s".formatted(socket, ProcessHandle.current().pid()));
            transfers.execute(() -> accept(server, transfers, events));
            monitor.checkCancelled();
            switch (Stream.generate(() -> next(events))
                    .dropWhile(event -> serve(event, transfers))
                    .findFirst()
                    .orElseThrow()) {
                case Event.Received _ -> {}
                case Event.Closed(var cause) -> throw cause;
                case Event.Cancelled _ -> throw new CancelledException();
            }
        } finally {
            monitor.removeCancelledListener(cancelled);
            Files.deleteIfExists(socket);
        }
    }

    private static Event next(BlockingQueue<Event> events) {
        try {
            return events.take();
        } catch (InterruptedException _) {
            Thread.currentThread().interrupt();
            return new Event.Cancelled();
        }
    }

    // --- [INTAKE]

    private void accept(
            ServerSocketChannel server, ExecutorService transfers, BlockingQueue<Event> events) {
        try {
            Stream.generate(() -> Uncheck.get(server::accept))
                    .forEach(channel ->
                            CompletableFuture.supplyAsync(() -> read(channel), transfers)
                                    .orTimeout(TRANSFER.toSeconds(), TimeUnit.SECONDS)
                                    .whenComplete((message, failure) ->
                                            Optional.ofNullable(failure)
                                                    .ifPresentOrElse(
                                                            cause -> {
                                                                log.accept(
                                                                        "Request intake failed, "
                                                                                + cause);
                                                                close(channel);
                                                            },
                                                            () ->
                                                                    events.add(
                                                                            new Event.Received(
                                                                                    channel,
                                                                                    message)))));
        } catch (UncheckedIOException exception) {
            events.add(new Event.Closed(exception.getCause()));
        }
    }

    private static Result<Message> read(SocketChannel channel) {
        try (BoundedInputStream input =
                        BoundedInputStream.builder()
                                .setInputStream(Channels.newInputStream(channel))
                                .setMaxCount(REQUEST_BYTES + 1L)
                                .setPropagateClose(false)
                                .get();
                var reader =
                        new BufferedReader(
                                new InputStreamReader(
                                        input, StandardCharsets.UTF_8.newDecoder()))) {
            return switch (reader.readLine()) {
                case null -> new Result.Failure<>("Request closed before a line");
                case String _ when input.getCount() > REQUEST_BYTES ->
                        new Result.Failure<>("Request exceeds %s bytes".formatted(REQUEST_BYTES));
                case String line -> Message.parse(line);
            };
        } catch (IOException exception) {
            return new Result.Failure<>(Result.cause(exception));
        }
    }

    // --- [REPLIES]

    private boolean serve(Event event, ExecutorService transfers) {
        return switch (event) {
            case Event.Received(var channel, Result.Success(Message.Stop _)) -> {
                close(channel);
                yield false;
            }
            case Event.Received(var channel, Result.Success(Message.Run run)) -> {
                reply(channel, handler.apply(run), transfers);
                yield true;
            }
            case Event.Received(var channel, Result.Failure(var cause)) -> {
                reply(channel, new Reply.Failed(Duration.ZERO, cause), transfers);
                yield true;
            }
            case Event.Closed _, Event.Cancelled _ -> false;
        };
    }

    private void reply(SocketChannel channel, Reply reply, ExecutorService transfers) {
        byte[] bytes = reply.text().getBytes(StandardCharsets.UTF_8);
        try {
            CompletableFuture.runAsync(
                            () -> Uncheck.accept(Channels.newOutputStream(channel)::write, bytes),
                            transfers)
                    .orTimeout(TRANSFER.toSeconds(), TimeUnit.SECONDS)
                    .join();
        } catch (CompletionException exception) {
            log.accept("Request reply failed, " + exception.getCause());
        } finally {
            close(channel);
        }
    }

    private void close(SocketChannel channel) {
        IOUtils.closeQuietly(
                channel, exception -> log.accept("Request connection did not close, " + exception));
    }
}
