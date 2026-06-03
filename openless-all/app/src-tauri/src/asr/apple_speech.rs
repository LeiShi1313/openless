#![cfg_attr(not(target_os = "macos"), allow(dead_code))]

#[cfg(target_os = "macos")]
mod platform {
    use std::ffi::{c_char, c_void, CStr, CString};
    use std::os::raw::c_long;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::mpsc::{self, Receiver, Sender};
    use std::sync::Arc;
    use std::time::Duration;

    use anyhow::{Context, Result};
    use parking_lot::Mutex;
    use tauri::{AppHandle, Emitter};

    use crate::asr::RawTranscript;

    pub const PROVIDER_ID: &str = "apple-speech-local";
    const PCM_SAMPLE_RATE_HZ: u64 = 16_000;
    const FINAL_RESULT_GRACE: Duration = Duration::from_secs(2);

    type ResultCallback = extern "C" fn(*mut c_void, *const c_char, bool);
    type ErrorCallback = extern "C" fn(*mut c_void, *const c_char);

    extern "C" {
        fn ol_apple_speech_session_create(
            locale_identifier: *const c_char,
            result_callback: ResultCallback,
            error_callback: ErrorCallback,
            userdata: *mut c_void,
        ) -> *mut c_void;
        fn ol_apple_speech_session_start(
            session: *mut c_void,
            error_buffer: *mut c_char,
            error_buffer_len: usize,
        ) -> bool;
        fn ol_apple_speech_session_append_pcm(
            session: *mut c_void,
            samples: *const i16,
            sample_count: usize,
        );
        fn ol_apple_speech_session_end_audio(session: *mut c_void);
        fn ol_apple_speech_session_cancel(session: *mut c_void);
        fn ol_apple_speech_session_release(session: *mut c_void);
    }

    pub fn is_apple_speech_local(id: &str) -> bool {
        id == PROVIDER_ID
    }

    enum SpeechEvent {
        Result { text: String, is_final: bool },
        Error(String),
    }

    struct CallbackState {
        tx: Sender<SpeechEvent>,
        app: AppHandle,
    }

    pub struct AppleSpeechLocalAsr {
        session: Mutex<Option<AppleSpeechSession>>,
        callback_state: *mut CallbackState,
        rx: Mutex<Option<Receiver<SpeechEvent>>>,
        last_text: Mutex<String>,
        pcm_bytes: Mutex<u64>,
        cancelled: AtomicBool,
    }

    unsafe impl Send for AppleSpeechLocalAsr {}
    unsafe impl Sync for AppleSpeechLocalAsr {}

    struct AppleSpeechSession {
        ptr: *mut c_void,
    }

    unsafe impl Send for AppleSpeechSession {}

    impl Drop for AppleSpeechSession {
        fn drop(&mut self) {
            unsafe {
                ol_apple_speech_session_release(self.ptr);
            }
        }
    }

    impl AppleSpeechLocalAsr {
        pub fn new(app: AppHandle, locale_identifier: Option<String>) -> Result<Self> {
            let locale = CString::new(locale_identifier.unwrap_or_default())
                .context("Apple Speech locale contains interior NUL")?;
            let (tx, rx) = mpsc::channel();
            let callback_state = Box::into_raw(Box::new(CallbackState {
                tx,
                app: app.clone(),
            }));
            let ptr = unsafe {
                ol_apple_speech_session_create(
                    locale.as_ptr(),
                    apple_speech_result_callback,
                    apple_speech_error_callback,
                    callback_state.cast(),
                )
            };
            if ptr.is_null() {
                unsafe {
                    drop(Box::from_raw(callback_state));
                }
                anyhow::bail!("Apple Speech session creation failed");
            }

            let mut error_buffer = vec![0i8; 1024];
            let started = unsafe {
                ol_apple_speech_session_start(ptr, error_buffer.as_mut_ptr(), error_buffer.len())
            };
            if !started {
                let message = unsafe { CStr::from_ptr(error_buffer.as_ptr()) }
                    .to_string_lossy()
                    .trim_matches(char::from(0))
                    .trim()
                    .to_string();
                unsafe {
                    ol_apple_speech_session_release(ptr);
                    drop(Box::from_raw(callback_state));
                }
                if message.is_empty() {
                    anyhow::bail!("Apple Speech recognition failed to start");
                }
                anyhow::bail!(message);
            }

            Ok(Self {
                session: Mutex::new(Some(AppleSpeechSession { ptr })),
                callback_state,
                rx: Mutex::new(Some(rx)),
                last_text: Mutex::new(String::new()),
                pcm_bytes: Mutex::new(0),
                cancelled: AtomicBool::new(false),
            })
        }

        pub fn buffer_duration_ms(&self) -> u64 {
            (*self.pcm_bytes.lock() / 2) * 1000 / PCM_SAMPLE_RATE_HZ
        }

        pub async fn transcribe(self: Arc<Self>) -> Result<RawTranscript> {
            let duration_ms = self.buffer_duration_ms();
            let session = self.session.lock().take();
            if let Some(session) = &session {
                unsafe {
                    ol_apple_speech_session_end_audio(session.ptr);
                }
            }

            let rx = self.rx.lock().take();
            let last = Arc::clone(&self);
            let text = tauri::async_runtime::spawn_blocking(move || {
                let _session = session;
                let Some(rx) = rx else {
                    return Ok(last.last_text.lock().clone());
                };
                let mut final_text = None;
                loop {
                    match rx.recv_timeout(FINAL_RESULT_GRACE) {
                        Ok(SpeechEvent::Result { text, is_final }) => {
                            *last.last_text.lock() = text.clone();
                            if is_final {
                                final_text = Some(text);
                                break;
                            }
                        }
                        Ok(SpeechEvent::Error(message)) => {
                            if last.cancelled.load(Ordering::SeqCst) {
                                break;
                            }
                            anyhow::bail!(message);
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => break,
                        Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    }
                }
                Ok(final_text.unwrap_or_else(|| last.last_text.lock().clone()))
            })
            .await
            .context("Apple Speech final result join failed")??;

            if self.cancelled.load(Ordering::SeqCst) {
                anyhow::bail!("Apple Speech recognition cancelled");
            }

            Ok(RawTranscript { text, duration_ms })
        }

        pub fn cancel(&self) {
            self.cancelled.store(true, Ordering::SeqCst);
            if let Some(session) = self.session.lock().take() {
                unsafe {
                    ol_apple_speech_session_cancel(session.ptr);
                }
            }
        }
    }

    impl Drop for AppleSpeechLocalAsr {
        fn drop(&mut self) {
            self.session.lock().take();
            if !self.callback_state.is_null() {
                unsafe {
                    drop(Box::from_raw(self.callback_state));
                }
                self.callback_state = std::ptr::null_mut();
            }
        }
    }

    impl crate::recorder::AudioConsumer for AppleSpeechLocalAsr {
        fn consume_pcm_chunk(&self, pcm: &[u8]) {
            if self.cancelled.load(Ordering::SeqCst) {
                return;
            }
            *self.pcm_bytes.lock() += pcm.len() as u64;
            let samples: Vec<i16> = pcm
                .chunks_exact(2)
                .map(|chunk| i16::from_le_bytes([chunk[0], chunk[1]]))
                .collect();
            if samples.is_empty() {
                return;
            }
            if let Some(session) = self.session.lock().as_ref() {
                unsafe {
                    ol_apple_speech_session_append_pcm(
                        session.ptr,
                        samples.as_ptr(),
                        samples.len(),
                    );
                }
            }
        }
    }

    extern "C" fn apple_speech_result_callback(
        userdata: *mut c_void,
        text: *const c_char,
        is_final: bool,
    ) {
        if userdata.is_null() || text.is_null() {
            return;
        }
        let state = unsafe { &*(userdata as *const CallbackState) };
        let text = unsafe { CStr::from_ptr(text) }
            .to_string_lossy()
            .to_string();
        if let Err(error) = state.app.emit("local-asr-token", text.clone()) {
            log::warn!("[apple-speech] emit partial failed: {error}");
        }
        let _ = state.tx.send(SpeechEvent::Result { text, is_final });
    }

    extern "C" fn apple_speech_error_callback(userdata: *mut c_void, message: *const c_char) {
        if userdata.is_null() || message.is_null() {
            return;
        }
        let state = unsafe { &*(userdata as *const CallbackState) };
        let message = unsafe { CStr::from_ptr(message) }
            .to_string_lossy()
            .to_string();
        let _ = state.tx.send(SpeechEvent::Error(message));
    }

    #[allow(dead_code)]
    fn _assert_status_size(_: c_long) {}
}

#[cfg(target_os = "macos")]
pub use platform::{is_apple_speech_local, AppleSpeechLocalAsr, PROVIDER_ID};

#[cfg(not(target_os = "macos"))]
pub const PROVIDER_ID: &str = "apple-speech-local";

#[cfg(not(target_os = "macos"))]
pub fn is_apple_speech_local(id: &str) -> bool {
    id == PROVIDER_ID
}
