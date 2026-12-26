use std::io;
#[cfg(unix)]
use std::os::fd::{AsFd, AsRawFd as _, OwnedFd};
#[cfg(unix)]
use std::os::unix::net;

#[cfg(unix)]
use nix::fcntl::{self, OFlag};
#[cfg(unix)]
use nix::sys::stat::Mode;
#[cfg(unix)]
use rustix::fs::{FileType, fstat};
use tokio::io::{AsyncRead, AsyncWrite};
#[cfg(unix)]
use tokio::net::UnixStream;
#[cfg(unix)]
use tokio::net::unix::pipe;
#[cfg(unix)]
use tokio_util::either::Either;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(unix)]
pub fn is_file_or_pipe(descriptor: impl AsFd) -> io::Result<bool> { Ok(matches!(FileType::from_raw_mode(fstat(descriptor)?.st_mode), FileType::Fifo | FileType::RegularFile)) }

#[cfg(unix)]
#[expect(unsafe_code, reason = "TIOCNOTTY ioctl releases the controlling terminal through FFI")]
pub fn detach() -> io::Result<()> {
    nix::ioctl_none_bad!(tiocnotty, nix::libc::TIOCNOTTY);
    match fcntl::open("/dev/tty", OFlag::O_RDWR | OFlag::O_NOCTTY | OFlag::O_CLOEXEC, Mode::empty()) {
        Err(nix::errno::Errno::ENXIO) => Ok(()),
        opened => unsafe { tiocnotty(opened?.as_raw_fd()) }.map(drop).map_err(io::Error::from),
    }
}

#[cfg(unix)]
fn attached<P, B>(descriptor: impl AsFd, piped: impl FnOnce(OwnedFd) -> io::Result<P>, blocking: impl FnOnce() -> B) -> io::Result<Either<UnixStream, Either<P, B>>> {
    let descriptor = descriptor.as_fd();
    match FileType::from_raw_mode(fstat(descriptor)?.st_mode) {
        FileType::Socket => {
            let socket = net::UnixStream::from(descriptor.try_clone_to_owned()?);
            socket.set_nonblocking(true)?;
            UnixStream::from_std(socket).map(Either::Left)
        }
        FileType::Fifo => piped(descriptor.try_clone_to_owned()?).map(|pipe| Either::Right(Either::Left(pipe))),
        _ => Ok(Either::Right(Either::Right(blocking()))),
    }
}

pub fn stdin() -> io::Result<impl AsyncRead + Send + Unpin + 'static> {
    cfg_select! {
        unix => attached(io::stdin(), pipe::Receiver::from_owned_fd, tokio::io::stdin),
        windows => Ok(tokio::io::stdin()),
    }
}

pub fn streams() -> io::Result<(impl AsyncRead + Send + Unpin + 'static, impl AsyncWrite + Send + Unpin + 'static)> {
    let stdout = cfg_select! {
        unix => attached(io::stdout(), pipe::Sender::from_owned_fd, tokio::io::stdout)?,
        windows => tokio::io::stdout(),
    };
    Ok((stdin()?, stdout))
}
