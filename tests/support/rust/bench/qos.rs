use crate::BenchError;

// --- [OPERATIONS] ----------------------------------------------------------------------

pub(crate) fn interactive<T>(run: impl FnOnce() -> Result<T, BenchError>) -> Result<T, BenchError> {
    cfg_select! {
        target_os = "macos" => {
            #[expect(unsafe_code, reason = "Darwin pthread QoS sets the calling thread's scheduling class, which threads it spawns inherit, and dereferences no pointer")]
            let status = unsafe { libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INTERACTIVE, 0) };
            match status {
                0 => run(),
                errno => Err(std::io::Error::from_raw_os_error(errno).into()),
            }
        }
        _ => run(),
    }
}
