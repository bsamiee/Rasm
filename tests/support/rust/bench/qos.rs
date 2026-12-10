use std::io;

// --- [OPERATIONS] ----------------------------------------------------------------------

#[cfg(target_os = "macos")]
pub fn request_interactive_qos() -> io::Result<()> {
    #[expect(unsafe_code, reason = "Darwin pthread QoS sets the calling thread's scheduling hint without dereferencing pointers")]
    let status = unsafe { libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE, 0) };
    match status {
        0 => Ok(()),
        errno => Err(io::Error::from_raw_os_error(errno)),
    }
}

#[cfg(not(target_os = "macos"))]
pub fn request_interactive_qos() -> io::Result<()> { Err(io::ErrorKind::Unsupported.into()) }
