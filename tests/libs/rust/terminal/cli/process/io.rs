use std::io;
#[cfg(unix)]
use std::process::Stdio;

use proptest::{prop_assert_eq, property_test};
use rasm_cli::process::{Group, lines};
use rstest::rstest;
use tempfile::TempDir;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::runtime::Builder;
use tokio::time::timeout;

use super::{BOUND, BUFFER, GRACE, peer};
use crate::errors::Failure;

// --- [TYPES] ---------------------------------------------------------------------------

#[cfg(unix)]
#[derive(Clone, Copy, Debug)]
enum StandardStream {
    Socket,
    Pipe,
    File,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

#[rstest]
#[case::empty(b"", 8, &[])]
#[case::zero_limit(b"data\n", 0, &[])]
#[case::blank(b"\n\n", 8, &["", ""])]
#[case::crlf(b"a\r\nb\r\n", 8, &["a", "b"])]
#[case::unterminated(b"tail", 8, &["tail"])]
#[case::under_limit(b"abc\n", 4, &["abc"])]
#[case::exact_limit(b"abcd\n", 4, &["abcd"])]
#[case::over_limit(b"abcde\nxy\n", 4, &["abcd", "xy"])]
#[case::utf8("aéz\nnext\n".as_bytes(), 2, &["a", "ne"])]
#[case::utf8_exact("a🦀\n".as_bytes(), 5, &["a🦀"])]
#[case::utf8_wider_than_limit("🦀\nx\n".as_bytes(), 1, &["", "x"])]
#[case::trailing_whitespace(b"a \t\r\nb \t\n", 8, &["a \t", "b \t"])]
#[case::bare_carriage_return(b"tail\r", 8, &["tail\r"])]
#[case::malformed(b"a\xffz\n", 8, &["a�z"])]
#[tokio::test]
async fn bounded_lines_keep_one_record_per_delimiter(#[case] bytes: &[u8], #[case] limit: u64, #[case] expected: &[&str]) {
    let mut got = Vec::new();
    lines(bytes, limit, |line| got.push(line.to_owned())).await;
    assert_eq!(got, expected, "line limit {limit}, bytes {bytes:?}");
}

#[tokio::test]
async fn read_failure_keeps_preceding_complete_records() {
    let reader = tokio_test::io::Builder::new().read(b"first\npartial").read_error(io::ErrorKind::ConnectionReset.into()).build();
    let mut got = Vec::new();
    lines(reader, 16, |line| got.push(line.to_owned())).await;
    assert_eq!(got, ["first"]);
}

#[tokio::test]
async fn split_async_reads_reassemble_utf8_and_crlf() -> Result<(), Failure> {
    let (mut writer, reader) = tokio::io::duplex(1);
    let mut got = Vec::new();
    let sending = async {
        writer.write_all("aé\r\nx \n".as_bytes()).await?;
        writer.shutdown().await
    };
    let (sent, ()) = timeout(BOUND, async { tokio::join!(sending, lines(reader, 8, |line| got.push(line.to_owned()))) }).await?;
    sent?;
    assert_eq!(got, ["aé", "x "]);
    Ok(())
}

#[property_test]
fn unicode_records_keep_whole_character_prefixes(#[strategy = "[^\\r\\n]{0,64}"] first: String, #[strategy = "[^\\r\\n]{0,64}"] second: String, #[strategy = 1_usize..128] limit: usize) {
    let expected = [&first, &second].map(|record| record.char_indices().take_while(|(offset, character)| offset + character.len_utf8() <= limit).map(|(_, character)| character).collect::<String>());
    let input = format!("{first}\n{second}\n");
    let runtime = Builder::new_current_thread().build()?;
    let mut got = Vec::new();
    runtime.block_on(lines(input.as_bytes(), limit.try_into()?, |line| got.push(line.to_owned())));
    prop_assert_eq!(got, expected, "line limit {}, input {:?}", limit, input);
}

#[tokio::test]
async fn a_record_larger_than_the_internal_buffer_does_not_create_extra_records() {
    let input = format!("{}\nnext\n", "z".repeat(40_000));
    let mut got = Vec::new();
    lines(input.as_bytes(), 4, |line| got.push(line.to_owned())).await;
    assert_eq!(got, ["zzzz", "next"]);
}

#[tokio::test]
async fn sized_stream_exchanges_more_than_buffer_and_half_closes() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let (mut child, mut reader, mut writer) = Group::connected(peer(folder.path(), "echo"), BUFFER, GRACE)?;
    let payload = (0_u32..150_000).flat_map(u32::to_be_bytes).collect::<Vec<_>>();
    let mut received = Vec::new();
    let bytes = &payload;
    let sending = async move {
        writer.write_all(bytes).await?;
        writer.shutdown().await
    };
    let (sent, received_size) = timeout(BOUND, async { tokio::join!(sending, reader.read_to_end(&mut received)) }).await?;
    sent?;
    received_size?;
    assert_eq!(received, payload);
    assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(0));
    Ok(())
}

#[tokio::test]
async fn stream_spawn_reports_missing_executable_and_io_cause() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let absent = folder.path().join("absent");
    let result = Group::connected(tokio::process::Command::new(&absent), BUFFER, GRACE);
    assert_eq!(result.err().map(|error| (error.program, error.source.kind())), Some((absent.into(), io::ErrorKind::NotFound)));
    Ok(())
}

#[cfg(unix)]
#[rstest]
#[case::socket(StandardStream::Socket)]
#[case::pipe(StandardStream::Pipe)]
#[case::file(StandardStream::File)]
#[tokio::test]
async fn standard_streams_preserve_binary_bytes_until_eof(#[case] stream: StandardStream) -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut command = peer(folder.path(), "standard");
    let input = b"stdin\0binary\xff\n";
    let (status, echoed) = timeout(BOUND, async {
        match stream {
            StandardStream::Socket => {
                let (mut child, mut read, mut write) = Group::connected(command, BUFFER, GRACE)?;
                write.write_all(input).await?;
                write.shutdown().await?;
                let mut echoed = Vec::new();
                read.read_to_end(&mut echoed).await?;
                Ok::<_, Failure>((child.wait().await?, echoed))
            }
            StandardStream::Pipe => {
                let mut child = command.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
                child.stdin.take().ok_or(core::panic::Location::caller())?.write_all(input).await?;
                let output = child.wait_with_output().await?;
                Ok((output.status, output.stdout))
            }
            StandardStream::File => {
                let (source, target) = (folder.path().join("source"), folder.path().join("target"));
                fs_err::tokio::write(&source, input).await?;
                let stdin = fs_err::tokio::File::open(source).await?.into_std().await.into_file();
                let stdout = fs_err::tokio::File::create(&target).await?.into_std().await.into_file();
                let mut child = command.stdin(stdin).stdout(stdout).spawn()?;
                Ok((child.wait().await?, fs_err::tokio::read(target).await?))
            }
        }
    })
    .await??;
    assert_eq!((status.code(), echoed.as_slice()), (Some(0), input.as_slice()), "{stream:?}");
    Ok(())
}
