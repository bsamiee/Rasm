use std::io;
#[cfg(unix)]
use std::process::Stdio;
use std::sync::LazyLock;

use proptest::{prop_assert_eq, property_test};
use rasm_process::{lines, spawn};
use rstest::rstest;
use tempfile::TempDir;
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::runtime::{Builder, Runtime};
use tokio::time::timeout;

use crate::{BOUND, Failure, GRACE, peer};

// --- [CONSTANTS] -----------------------------------------------------------------------

static RUNTIME: LazyLock<io::Result<Runtime>> = LazyLock::new(|| Builder::new_current_thread().build());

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
    let runtime = RUNTIME.as_ref().map_err(|error| proptest::test_runner::TestCaseError::fail(error.to_string()))?;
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
    let (mut child, mut reader, mut writer) = spawn(peer(folder.path(), "echo"), 4096, GRACE)?;
    let payload = (0_u32..150_000).flat_map(u32::to_be_bytes).collect::<Vec<_>>();
    let mut received = Vec::new();
    let sending = async {
        writer.write_all(&payload).await?;
        writer.shutdown().await
    };
    let (sent, read) = timeout(BOUND, async { tokio::join!(sending, reader.read_to_end(&mut received)) }).await?;
    sent?;
    read?;
    assert_eq!(received, payload);
    assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(0));
    Ok(())
}

#[tokio::test]
async fn zero_buffer_reports_invalid_input() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let result = spawn(peer(folder.path(), "echo"), 0, GRACE);
    assert_eq!(result.err().map(|error| (error.program, error.source.kind())), Some((env!("CARGO_BIN_EXE_proc-peer").into(), io::ErrorKind::InvalidInput)));
    Ok(())
}

#[tokio::test]
async fn stream_spawn_reports_missing_executable_and_io_cause() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let absent = folder.path().join("absent");
    let result = spawn(tokio::process::Command::new(&absent), 4096, GRACE);
    assert_eq!(result.err().map(|error| (error.program, error.source.kind())), Some((absent.into(), io::ErrorKind::NotFound)));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn standard_over_socket() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let (mut child, mut read, mut write) = spawn(peer(folder.path(), "standard"), 4096, GRACE)?;
    let input = b"socket\0payload\xff\n";
    write.write_all(input).await?;
    write.shutdown().await?;
    let mut got = Vec::new();
    timeout(BOUND, read.read_to_end(&mut got)).await??;
    assert_eq!(got, input);
    assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(0));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn standard_over_pipes() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let mut child = peer(folder.path(), "standard").stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
    let input = b"pipe\0payload\xff\n";
    let mut write = child.stdin.take().ok_or(Failure::Missing("stdin"))?;
    write.write_all(input).await?;
    drop(write);
    let output = timeout(BOUND, child.wait_with_output()).await??;
    assert_eq!((output.status.code(), output.stdout.as_slice()), (Some(0), input.as_slice()));
    Ok(())
}

#[cfg(unix)]
#[tokio::test]
async fn standard_over_regular_files() -> Result<(), Failure> {
    let folder = TempDir::new_in(env!("CARGO_TARGET_TMPDIR"))?;
    let (source, target) = (folder.path().join("source"), folder.path().join("target"));
    let input = b"file\0payload\xff\n";
    fs_err::write(&source, input)?;
    let mut child = peer(folder.path(), "standard").stdin(fs_err::File::open(source)?.into_file()).stdout(fs_err::File::create(&target)?.into_file()).spawn()?;
    assert_eq!(timeout(BOUND, child.wait()).await??.code(), Some(0));
    assert_eq!(fs_err::read(target)?, input);
    Ok(())
}
