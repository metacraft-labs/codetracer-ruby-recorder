#![allow(clippy::missing_safety_doc)]

use std::collections::HashMap;
use std::sync::Mutex;
use std::{
    ffi::CStr,
    mem::transmute,
    os::raw::{c_char, c_int, c_long, c_void},
    path::Path,
    ptr,
    string::FromUtf8Error,
};

use codetracer_trace_types::{
    EventLogKind, FullValueRecord, Line, TypeId, TypeKind, ValueRecord, NONE_TYPE_ID,
};
use codetracer_trace_writer_nim::{
    create_trace_writer, read_span_stream_json, trace_writer::TraceWriter, NimTraceReaderHandle,
    SpanRecord, StreamingValueEncoder, TraceEventsFileFormat, SPAN_STATUS_ERROR,
};
use rb_sys::{
    rb_add_event_hook2, rb_any_to_s, rb_ary_entry, rb_cArray, rb_cObject, rb_cProc, rb_cRange,
    rb_cRegexp, rb_cStruct, rb_cThread, rb_cTime, rb_check_typeddata, rb_const_defined,
    rb_const_get, rb_data_type_struct__bindgen_ty_1, rb_data_type_t, rb_data_typed_object_wrap,
    rb_define_alloc_func, rb_define_class, rb_define_method, rb_define_singleton_method,
    rb_eIOError, rb_event_flag_t, rb_event_hook_flag_t, rb_event_hook_func_t, rb_funcall,
    rb_gc_register_address, rb_gc_unregister_address, rb_hash_aref, rb_id2name, rb_id2sym,
    rb_intern, rb_intern2, rb_method_boundp, rb_method_call, rb_mod_name, rb_num2dbl, rb_num2long,
    rb_num2ull, rb_obj_class, rb_obj_classname, rb_obj_is_kind_of, rb_profile_frame_label,
    rb_profile_frames, rb_protect, rb_raise, rb_remove_event_hook_with_data, rb_set_errinfo,
    rb_string_value_cstr, rb_sym2id, rb_thread_current, rb_trace_arg_t, rb_tracearg_binding,
    rb_tracearg_callee_id, rb_tracearg_event_flag, rb_tracearg_lineno, rb_tracearg_method_id,
    rb_tracearg_path, rb_tracearg_raised_exception, rb_tracearg_return_value, rb_tracearg_self,
    rb_ull2inum, rb_utf8_str_new, Qfalse, Qnil, Qtrue, ID, NIL_P, RARRAY_LEN, RB_FLOAT_TYPE_P,
    RB_INTEGER_TYPE_P, RB_SYMBOL_P, RB_TYPE_P, RSTRING_LEN, RSTRING_PTR, RUBY_EVENT_B_CALL,
    RUBY_EVENT_B_RETURN, RUBY_EVENT_CALL, RUBY_EVENT_LINE, RUBY_EVENT_RAISE, RUBY_EVENT_RETURN,
    VALUE,
};

use tracer_lock::{protect, GuardedTracer, RubyRaised};

type RubyEventHook = unsafe extern "C" fn(rb_event_flag_t, VALUE, VALUE, ID, VALUE);
type RubyMethod = unsafe extern "C" fn() -> VALUE;

unsafe fn ruby_array_entry(array: VALUE, index: usize) -> VALUE {
    rb_ary_entry(array, index as c_long)
}

/// Whether recorder-internal diagnostics are enabled.
///
/// Opt-in on purpose: a recorder that chatters on stderr changes the observable
/// behaviour of the program it is supposed to be observing.  Kept as a
/// predicate (rather than a `debug!(...)` helper taking a formatted `String`)
/// so the hot event-hook paths do not build a message they will throw away.
fn debug_enabled() -> bool {
    std::env::var_os("CODETRACER_RUBY_RECORDER_DEBUG").is_some()
}

/// The tracer lock, and the ONLY route to the trace writer behind it.
///
/// # The hazard this module exists to close
///
/// A Ruby exception does not unwind the Rust stack.  `rb_raise` (and every
/// Ruby method that raises, and every MRI conversion helper that raises)
/// `longjmp`s to the nearest `EC_JUMP_TAG` frame, and **every Rust frame in
/// between is skipped without running its destructors**.  A live `MutexGuard`
/// on `Recorder::tracer` in one of those frames is therefore never released:
/// the mutex stays locked forever and the next `flush_trace` — or the next
/// event-hook callback — blocks on `lock()` for the rest of the process's
/// life.  The symptom is a process parked in `futex_wait_queue` producing no
/// output and no diagnostic at all.
///
/// This is not a hazard the value encoder can avoid by being careful.  Every
/// object it inspects may define `to_a`, `members`, `values`, `to_h`,
/// `begin`, `end`, `source`, `instance_variables`, `instance_variable_get` or
/// `to_s` in Ruby, and any of those may raise; `rb_num2long` raises
/// `RangeError` for an Integer above `2**63`; `rb_string_value_cstr` raises
/// `ArgumentError` for a String containing a NUL byte.  Auditing ~20 call
/// sites would only leave the next `rb_funcall` somebody adds as a fresh
/// landmine.
///
/// # The structure
///
/// [`GuardedTracer::with`] owns the `MutexGuard` **outside** the `rb_protect`
/// region that the writer is used from.  A `longjmp` from any depth inside the
/// body lands in `rb_protect`'s frame, `with` then returns *normally*, and the
/// guard is dropped by ordinary Rust scope exit.  The `Mutex` field is private
/// to this module, so it is the **compiler**, not a comment, that stops a
/// caller from taking the lock and then calling Ruby underneath it.
///
/// [`protect`] is the same primitive without the lock, for narrowing the blast
/// radius *inside* a `with` body: a raise caught by an inner `protect` costs
/// one value, whereas one caught by the outer `with` costs the rest of the
/// event.
///
/// # What a caught raise does cost
///
/// The skipped destructors also mean any Rust allocation live at the moment of
/// the raise (a `String` name, a `Vec<u8>` of CBOR) is leaked.  That is a
/// bounded, per-occurrence leak on a path that used to hang the process
/// outright, and it is why the protected regions here are kept small.
mod tracer_lock {
    use super::*;

    /// A Ruby exception unwound out of a protected region: the operation did
    /// not complete and produced no value.
    ///
    /// Deliberately payload-free — the exception has already been discarded
    /// with `rb_set_errinfo(nil)`, because a recorder that let `$!` survive
    /// would change what the traced program observes.
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    pub struct RubyRaised;

    /// The closure and its result, addressed by the `rb_protect` trampoline.
    ///
    /// `body` is an `Option` so the trampoline can *move* the `FnOnce` out;
    /// `result` stays `None` when Ruby raised, which is exactly the signal
    /// [`protect`] reports.
    struct ProtectedCall<F, R> {
        body: Option<F>,
        result: Option<R>,
    }

    unsafe extern "C" fn protect_trampoline<F, R>(payload: VALUE) -> VALUE
    where
        F: FnOnce() -> R,
    {
        let call = &mut *(payload as *mut ProtectedCall<F, R>);
        if let Some(body) = call.body.take() {
            call.result = Some(body());
        }
        Qnil.into()
    }

    /// Run `body` with a Ruby exception handler installed around it.
    ///
    /// Returns `Err(RubyRaised)` — never propagates — when Ruby raised (or
    /// threw) anywhere inside.  Callers get a `Result` rather than an
    /// `Option`-shaped silence so that "Ruby blew up here" has to be handled
    /// explicitly at every site.
    ///
    /// # Safety
    ///
    /// Must be called with the GVL held (i.e. from Ruby-facing code).  `body`
    /// must not hold a lock or any other value whose `Drop` is required for
    /// correctness, because a raise skips it — see the module docs.
    pub unsafe fn protect<F, R>(body: F) -> Result<R, RubyRaised>
    where
        F: FnOnce() -> R,
    {
        let mut call = ProtectedCall {
            body: Some(body),
            result: None,
        };
        let mut state: c_int = 0;
        rb_protect(
            Some(protect_trampoline::<F, R>),
            &mut call as *mut ProtectedCall<F, R> as VALUE,
            &mut state,
        );
        if state != 0 {
            // Drop the pending exception: it belongs to the recorder's own
            // bookkeeping, not to the traced program.
            rb_set_errinfo(Qnil.into());
            if debug_enabled() {
                eprintln!(
                    "codetracer-ruby-recorder: a Ruby exception was raised inside the recorder \
                     and discarded (tag {state})"
                );
            }
            return Err(RubyRaised);
        }
        call.result.take().ok_or(RubyRaised)
    }

    /// The trace writer, reachable only from inside a protected region.
    ///
    /// See the module documentation for why the `Mutex` is private.
    pub struct GuardedTracer(Mutex<Box<dyn TraceWriter>>);

    impl GuardedTracer {
        pub fn new(writer: Box<dyn TraceWriter>) -> GuardedTracer {
            GuardedTracer(Mutex::new(writer))
        }

        /// Lock the tracer and hand the writer to `body`, which runs under
        /// `rb_protect`.
        ///
        /// The guard lives in THIS frame, outside the protected region, so a
        /// Ruby exception raised at any depth inside `body` returns control
        /// here normally and the lock is released by ordinary scope exit.
        ///
        /// # Safety
        ///
        /// Must be called with the GVL held.  Must not be called re-entrantly:
        /// the mutex is not recursive, so a `with` nested inside another
        /// `with` would deadlock.  Ruby code executed inside `body` is kept
        /// from re-entering through the event hook by `RecorderData::in_event_hook`.
        pub unsafe fn with<F, R>(&self, body: F) -> Result<R, RubyRaised>
        where
            F: FnOnce(&mut dyn TraceWriter) -> R,
        {
            // A poisoned mutex is only reachable through a Rust panic, which is
            // undefined behaviour across this FFI boundary anyway; recovering
            // the writer keeps a panic from becoming a *second* way to wedge.
            let mut guard = self
                .0
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            let writer: *mut dyn TraceWriter = &mut **guard;
            let outcome = protect(move || body(&mut *writer));
            drop(guard);
            outcome
        }
    }
}

#[cfg(test)]
mod shared_trace_storage_adapter_tests {
    use codetracer_ctfs::trace_storage::{
        ManagedTraceSender, ManagedUploadKind, ManagedUploadObject, ManagedUploadReceipt,
        SenderError, SenderHealth, SharedSenderBackend, TraceStorageConfig, TRACE_STORAGE_SCHEMA,
    };

    #[test]
    fn ruby_recorder_binds_shared_trace_storage_config() {
        let config = TraceStorageConfig::from_json(include_str!(
            "../../../../../../codetracer-trace-format/codetracer_ctfs/tests/fixtures/trace_storage/storage_config.full.json"
        ))
        .expect("shared trace-storage fixture parses through codetracer_ctfs");

        assert_eq!(config.schema, TRACE_STORAGE_SCHEMA);
        assert_eq!(config.replication.target_replicas, 2);
        assert!(config.shard_policy.enabled);
    }

    #[derive(Default)]
    struct RubyBindingBackend {
        uploaded: Vec<String>,
    }

    impl SharedSenderBackend for RubyBindingBackend {
        fn upload_slice(
            &mut self,
            object: &ManagedUploadObject,
        ) -> Result<ManagedUploadReceipt, SenderError> {
            self.upload(object)
        }

        fn upload_materialized_artifact(
            &mut self,
            object: &ManagedUploadObject,
        ) -> Result<ManagedUploadReceipt, SenderError> {
            self.upload(object)
        }

        fn upload_manifest(
            &mut self,
            object: &ManagedUploadObject,
        ) -> Result<ManagedUploadReceipt, SenderError> {
            self.upload(object)
        }

        fn finalize(
            &mut self,
            _request: &codetracer_ctfs::trace_storage::ManagedFinalizeRequest,
        ) -> Result<(), SenderError> {
            Ok(())
        }

        fn health(&self) -> SenderHealth {
            SenderHealth {
                healthy: true,
                message: "ruby binding backend".to_string(),
            }
        }
    }

    impl RubyBindingBackend {
        fn upload(
            &mut self,
            object: &ManagedUploadObject,
        ) -> Result<ManagedUploadReceipt, SenderError> {
            self.uploaded.push(object.object_key.clone());
            Ok(ManagedUploadReceipt {
                object_key: object.object_key.clone(),
                storage_pool_id: "shared-local".to_string(),
                storage_server_id: "local-storage-1".to_string(),
                storage_endpoint_uri: "local://codetracer-ci/storage-service".to_string(),
            })
        }
    }

    #[test]
    fn ruby_recorder_uses_shared_managed_sender_for_materialized_artifacts() {
        let mut sender = ManagedTraceSender::new(RubyBindingBackend::default(), "ruby-finalize");
        sender
            .upload_materialized_artifact(ManagedUploadObject {
                object_key: "traces/tenant/ruby/materialized-trace-v1.json".to_string(),
                local_path: "/tmp/ruby/materialized-trace-v1.json".to_string(),
                content_length: 256,
                sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
                    .to_string(),
                kind: ManagedUploadKind::MaterializedArtifact {
                    artifact_kind: "materialized_trace_v1".to_string(),
                },
            })
            .unwrap();
        assert_eq!(sender.backend().uploaded.len(), 1);
    }
}

struct InternedSymbols {
    to_s: ID,
    local_variables: ID,
    local_variable_get: ID,
    instance_method: ID,
    parameters: ID,
    to_a: ID,
    begin: ID,
    end: ID,
    to_i: ID,
    nsec: ID,
    source: ID,
    options: ID,
    members: ID,
    values: ID,
    to_h: ID,
    instance_variables: ID,
    instance_variable_get: ID,
    set_const: ID,
    open_struct_const: ID,
}

impl InternedSymbols {
    unsafe fn new() -> InternedSymbols {
        InternedSymbols {
            to_s: rb_intern!("to_s"),
            local_variables: rb_intern!("local_variables"),
            local_variable_get: rb_intern!("local_variable_get"),
            instance_method: rb_intern!("instance_method"),
            parameters: rb_intern!("parameters"),
            to_a: rb_intern!("to_a"),
            begin: rb_intern!("begin"),
            end: rb_intern!("end"),
            to_i: rb_intern!("to_i"),
            nsec: rb_intern!("nsec"),
            source: rb_intern!("source"),
            options: rb_intern!("options"),
            members: rb_intern!("members"),
            values: rb_intern!("values"),
            to_h: rb_intern!("to_h"),
            instance_variables: rb_intern!("instance_variables"),
            instance_variable_get: rb_intern!("instance_variable_get"),
            set_const: rb_intern!("Set"),
            open_struct_const: rb_intern!("OpenStruct"),
        }
    }
}

struct RecorderData {
    // Stable Box-owned root; unregister before freeing this field.
    main_receiver: VALUE,
    active: bool,
    in_event_hook: bool,
    last_thread_id: Option<u64>,
    id: InternedSymbols,
    set_class: VALUE,
    open_struct_class: VALUE,
    int_type_id: TypeId,
    float_type_id: TypeId,
    bool_type_id: TypeId,
    string_type_id: TypeId,
    symbol_type_id: TypeId,
    error_type_id: TypeId,
    /// Per thread (keyed like `last_thread_id`), one entry per `b_call` the
    /// hook handled, innermost last: `true` when it registered a call for
    /// it, `false` for the body of a `define_method` method, whose frame its
    /// `call` already opened.  Each `b_return` pops its block's entry, so a
    /// block's return is registered exactly when its call was, and a
    /// `b_return` with no handled `b_call` (recording started inside that
    /// block) registers nothing instead of closing an enclosing frame.
    block_frames: HashMap<u64, Vec<bool>>,
    /// Set by a `call` whose frame is a block's (a `define_method` method,
    /// see [`frame_is_block`]); the very next event MRI fires is the `b_call`
    /// for that same frame, which must not open a second one.
    bmethod_call_pending: bool,
}

struct Recorder {
    /// The trace writer.  Reachable only through [`GuardedTracer::with`] —
    /// see the `tracer_lock` module docs for why that indirection is not
    /// optional.
    tracer: GuardedTracer,
    data: RecorderData,
    out_dir: String,
    /// Reusable streaming CBOR encoder — avoids building intermediate
    /// `ValueRecord` trees when encoding Ruby values.  Reset between
    /// each top-level value encoding.
    streaming_encoder: StreamingValueEncoder,
}

fn should_ignore_path(path: &str) -> bool {
    const PATTERNS: [&str; 5] = [
        "codetracer_ruby_recorder.rb",
        "lib/ruby",
        "recorder.rb",
        "codetracer_pure_ruby_recorder.rb",
        "gems/",
    ];
    if path.starts_with("<internal:") {
        return true;
    }
    // A gem's specification is Ruby that RubyGems evaluates whenever it
    // activates the gem, and it lives in `<gem home>/specifications/`, beside
    // `gems/` rather than inside it. In a per-user gem home
    // (`~/.local/share/gem/ruby/<ver>/`) neither pattern above covers it, so a
    // gem activated lazily mid-request (Ruby 3.4's error_highlight loading
    // prism while an exception is being reported, for one) recorded steps in
    // the gemspec, and a request's last step landed there instead of in the
    // application.
    if path.ends_with(".gemspec") {
        return true;
    }
    PATTERNS.iter().any(|p| path.contains(p))
}

/// Whether the event belongs to one of the recorder's own frames, judged by
/// its receiver: a `CodeTracer::RubyRecorder`, whose `start`, `stop`,
/// `record_event` and `flush_trace` run on the traced program's thread, or a
/// `CodeTracerNativeRecorder`.
///
/// The recorder's frames are recognised by receiver, and by source path in
/// [`should_ignore_path`], never by method name. A program's own method named
/// `start`, `stop`, `flush_trace`, `record_event`, `enable_tracing` or
/// `disable_tracing` (an `Engine#start`, a `Server#stop`) is one of the
/// program's calls like any other. Filtering those names dropped its call and
/// return events, so the call was missing from the trace and its body was
/// recorded in the caller's frame; the pure-Ruby oracle, which filters by
/// path only, records it.
unsafe fn should_ignore_receiver(arg: *mut rb_trace_arg_t) -> bool {
    let self_val = rb_tracearg_self(arg);
    if NIL_P(self_val) {
        return false;
    }
    let class_name = cstr_to_string(rb_obj_classname(self_val)).unwrap_or_default();
    class_name == "CodeTracer::RubyRecorder" || class_name == "CodeTracerNativeRecorder"
}

// Legacy tree-based helpers (value_type_id, struct_value, to_value) have been
// removed — the streaming encoder encodes Ruby values directly to CBOR
// bytes without building intermediate ValueRecord trees.

unsafe extern "C" fn recorder_free(ptr: *mut c_void) {
    if !ptr.is_null() {
        let mut recorder = Box::from_raw(ptr as *mut Recorder);
        rb_gc_unregister_address(&mut recorder.data.main_receiver);
        drop(recorder);
    }
}

static mut RECORDER_TYPE: rb_data_type_t = rb_data_type_t {
    wrap_struct_name: c"Recorder".as_ptr() as *const c_char,
    function: rb_data_type_struct__bindgen_ty_1 {
        dmark: None,
        dfree: Some(recorder_free),
        dsize: None,
        dcompact: None,
        reserved: [ptr::null_mut(); 1],
    },
    parent: ptr::null(),
    data: ptr::null_mut(),
    flags: 0 as VALUE,
};

unsafe fn get_recorder(obj: VALUE) -> *mut Recorder {
    let ty = std::ptr::addr_of!(RECORDER_TYPE) as *const rb_data_type_t;
    let ptr = rb_check_typeddata(obj, ty);
    if ptr.is_null() {
        rb_raise(
            rb_eIOError,
            c"Invalid recorder object".as_ptr() as *const c_char,
        );
    }
    ptr as *mut Recorder
}

unsafe extern "C" fn ruby_recorder_alloc(klass: VALUE) -> VALUE {
    let mut recorder = Box::new(Recorder {
        tracer: GuardedTracer::new(create_trace_writer(
            "ruby",
            &[],
            TraceEventsFileFormat::Ctfs,
        )),
        data: RecorderData {
            main_receiver: Qnil.into(),
            active: false,
            in_event_hook: false,
            last_thread_id: None,
            id: InternedSymbols::new(),
            set_class: Qnil.into(),
            open_struct_class: Qnil.into(),
            int_type_id: TypeId::default(),
            float_type_id: TypeId::default(),
            bool_type_id: TypeId::default(),
            string_type_id: TypeId::default(),
            symbol_type_id: TypeId::default(),
            error_type_id: TypeId::default(),
            block_frames: HashMap::new(),
            bmethod_call_pending: false,
        },
        out_dir: String::new(),
        streaming_encoder: StreamingValueEncoder::new(),
    });
    // Bind the trusted native Binding#receiver rather than evaluating `self`,
    // whose context is the current C-method receiver.
    let main_receiver = protect(|| {
        let binding_class = rb_const_get(rb_cObject, rb_intern(c"Binding".as_ptr()));
        let binding = rb_const_get(rb_cObject, rb_intern(c"TOPLEVEL_BINDING".as_ptr()));
        let method = rb_funcall(
            binding_class,
            rb_intern(c"instance_method".as_ptr()),
            1,
            rb_id2sym(rb_intern(c"receiver".as_ptr())),
        );
        if !NIL_P(rb_funcall(
            method,
            rb_intern(c"source_location".as_ptr()),
            0,
        )) {
            rb_raise(
                rb_eIOError,
                c"CodeTracer requires native Binding receiver inspection".as_ptr(),
            );
        }
        let bound = rb_funcall(method, rb_intern(c"bind".as_ptr()), 1, binding);
        rb_method_call(0, ptr::null(), bound)
    });
    recorder.data.main_receiver = match main_receiver {
        Ok(value) => value,
        Err(_) => {
            drop(recorder);
            raise_io_error("Failed to obtain the real Ruby main receiver")
        }
    };
    rb_gc_register_address(&mut recorder.data.main_receiver);
    let ty = std::ptr::addr_of!(RECORDER_TYPE) as *const rb_data_type_t;
    let recorder_ptr = Box::into_raw(recorder);
    match protect(|| rb_data_typed_object_wrap(klass, recorder_ptr as *mut c_void, ty)) {
        Ok(value) => value,
        Err(_) => {
            recorder_free(recorder_ptr as *mut c_void);
            raise_io_error("Failed to wrap the Ruby recorder")
        }
    }
}

unsafe extern "C" fn enable_tracing(self_val: VALUE) -> VALUE {
    let recorder = &mut *get_recorder(self_val);
    if !recorder.data.active {
        // Ruby documents internal thread-event callbacks as running without
        // the GVL for most events. The recorder writes through the Nim trace
        // writer, so thread lifecycle events are recorded from the regular
        // Ruby event hook below, where the GVL and recorder invariants hold.

        let raw_cb: unsafe extern "C" fn(VALUE, *mut rb_trace_arg_t) = event_hook_raw;
        let func: rb_event_hook_func_t = Some(transmute::<
            unsafe extern "C" fn(VALUE, *mut rb_trace_arg_t),
            RubyEventHook,
        >(raw_cb));
        rb_add_event_hook2(
            func,
            RUBY_EVENT_LINE
                | RUBY_EVENT_CALL
                | RUBY_EVENT_RETURN
                | RUBY_EVENT_B_CALL
                | RUBY_EVENT_B_RETURN
                | RUBY_EVENT_RAISE,
            self_val,
            rb_event_hook_flag_t::RUBY_EVENT_HOOK_FLAG_RAW_ARG,
        );
        recorder.data.active = true;
    }
    Qnil.into()
}

unsafe extern "C" fn disable_tracing(self_val: VALUE) -> VALUE {
    let recorder = &mut *get_recorder(self_val);
    if recorder.data.active {
        recorder.data.active = false;
        let raw_cb: unsafe extern "C" fn(VALUE, *mut rb_trace_arg_t) = event_hook_raw;
        let func: rb_event_hook_func_t = Some(transmute::<
            unsafe extern "C" fn(VALUE, *mut rb_trace_arg_t),
            RubyEventHook,
        >(raw_cb));
        rb_remove_event_hook_with_data(func, self_val);

        // Close the implicit top-level call opened in `initialize`.
        //
        // The Nim multi-stream call writer pairs `register_call` with
        // `register_return`: the call record is only persisted when its
        // matching return arrives (it stores the entry/exit step range
        // computed from the step counter at call/return time).  Without
        // this closing return, the `<top-level>` call record is never
        // written, leaving steps that occur before the first user call
        // (e.g. class definition steps in rb_sudoku_solver) with no
        // enclosing call entry.  The downstream db-backend's
        // `call_key_for_step` then returns CallKey(-1) for those steps
        // and the calltrace pane renders nothing.
        let _ = recorder
            .tracer
            .with(|tracer| TraceWriter::register_return_cbor(tracer, &[]));
    }
    Qnil.into()
}

// Hard-pinned to the canonical CTFS multi-stream output: like every
// CodeTracer recorder, this one writes CTFS only.  The recorder no longer
// accepts a format parameter: the JSON / Binary / BinaryV0 dispatch arms
// have been removed.  `ct print` (shipped with
// codetracer-trace-format-nim) is the canonical way to convert a
// recorded `*.ct` bundle into JSON or human-readable text.
fn begin_trace(dir: &Path) -> Result<Box<dyn TraceWriter>, Box<dyn std::error::Error>> {
    let mut tracer = create_trace_writer("ruby", &[], TraceEventsFileFormat::Ctfs);
    std::fs::create_dir_all(dir)?;
    tracer.set_workdir(dir);
    let events = dir.join("trace.ct");

    TraceWriter::begin_writing_trace_events(&mut *tracer, &events)?;

    Ok(tracer)
}

fn flush_to_dir(tracer: &mut dyn TraceWriter) -> Result<(), Box<dyn std::error::Error>> {
    TraceWriter::finish_writing_trace_events(tracer)?;
    tracer.write_meta_dat("codetracer-ruby-recorder")?;
    // For the CTFS multi-stream backend, `close()` is the step that
    // actually writes the `.ct` container file to disk. Without this
    // call, CTFS traces produce no output files.
    TraceWriter::close(tracer)?;
    Ok(())
}

unsafe fn cstr_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok().map(|s| s.to_string())
}

unsafe fn rstring_lossy(val: VALUE) -> String {
    rstring_checked(val).unwrap_or_default()
}

/// A Ruby value's bytes as a Rust `String`.
///
/// An actual `T_STRING` is read straight out of the object's buffer.  That is
/// not just a fast path: `rb_string_value_cstr` RAISES `ArgumentError` when
/// the string contains a NUL byte, and a raise here is a wedge (see
/// `tracer_lock`) — which is exactly how a user object whose `to_s` returns
/// `"bad\0name"` used to hang the recorder *despite* the `rb_protect` around
/// the `to_s` call itself.  Reading the buffer directly also preserves
/// embedded NULs instead of truncating at the first one.
///
/// A non-String still goes through MRI's conversion (which may call `to_str`
/// and may raise), so callers must reach that path from inside a protected
/// region.
unsafe fn rstring_checked(val: VALUE) -> Result<String, FromUtf8Error> {
    if RB_TYPE_P(val, rb_sys::ruby_value_type::RUBY_T_STRING) {
        let ptr = RSTRING_PTR(val);
        let len = RSTRING_LEN(val) as usize;
        if ptr.is_null() || len == 0 {
            return Ok(String::new());
        }
        let bytes = std::slice::from_raw_parts(ptr as *const u8, len);
        return String::from_utf8(bytes.to_vec());
    }
    let mut value = val;
    let ptr = rb_string_value_cstr(&mut value);
    if ptr.is_null() {
        return Ok(String::new());
    }
    String::from_utf8(CStr::from_ptr(ptr).to_bytes().to_vec())
}

unsafe fn rstring_checked_or_empty(val: VALUE) -> String {
    if NIL_P(val) {
        String::default()
    } else {
        rstring_checked(val).unwrap_or_default()
    }
}

/// `val.to_s` as a Rust `String`, or an empty string when Ruby raised.
///
/// BOTH halves of the conversion are protected, not just the `to_s` dispatch:
/// `to_s` is arbitrary user code and may raise, and so may turning its result
/// into bytes when that result is not a plain String (or contains a NUL —
/// see [`rstring_checked`]).
unsafe fn value_to_string_exception_safe(recorder: &RecorderData, val: VALUE) -> String {
    if RB_TYPE_P(val, rb_sys::ruby_value_type::RUBY_T_STRING) {
        return rstring_lossy(val);
    }
    protect(|| rstring_lossy(rb_funcall(val, recorder.id.to_s, 0))).unwrap_or_default()
}

/// A Ruby Integer as an `i64`, or `None` when it does not fit in one.
///
/// `rb_num2long` RAISES `RangeError` for an Integer outside the machine word —
/// `2 ** 70` is enough — and a raise from inside the event hook is not merely a
/// lost value: it `longjmp`s straight out of the caller, past any live
/// `MutexGuard` on the tracer (see the `tracer_lock` module docs).  Recording a
/// program that computes a big integer therefore used to hang it (reproducible
/// with two lines of Ruby and no middleware in sight).  [`protect`] turns that
/// into a `None` the caller can encode some other way.
unsafe fn ruby_integer_to_i64(val: VALUE) -> Option<i64> {
    protect(|| rb_num2long(val) as i64).ok()
}

/// Maximum recursion depth for streaming encoding. Prevents stack overflow
/// from deeply nested Ruby structures and stays within the encoder's
/// compound nesting limit (32 levels).
const MAX_STREAMING_DEPTH: usize = 10;

/// Encode a Ruby `VALUE` directly to CBOR bytes using the streaming encoder,
/// bypassing intermediate `ValueRecord` tree allocation.
///
/// This is the streaming fast path — analogous to the Python recorder's
/// streaming encoder.
/// Ruby objects are walked recursively and encoded via `StreamingValueEncoder`
/// C FFI calls.
unsafe fn encode_ruby_value_streaming(
    recorder: &mut RecorderData,
    tracer: &mut dyn TraceWriter,
    encoder: &mut StreamingValueEncoder,
    val: VALUE,
    depth: usize,
) {
    if depth == 0 {
        encoder.write_none(recorder.error_type_id);
        return;
    }
    if NIL_P(val) {
        encoder.write_none(recorder.error_type_id);
        return;
    }
    if val == (Qtrue as VALUE) || val == (Qfalse as VALUE) {
        encoder.write_bool(val == (Qtrue as VALUE), recorder.bool_type_id);
        return;
    }
    if rb_obj_is_kind_of(val, rb_cArray) != 0 {
        let len = RARRAY_LEN(val) as usize;
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Seq, "Array");
        encoder.begin_sequence(type_id, len);
        for i in 0..len {
            let elem = ruby_array_entry(val, i);
            encode_ruby_value_streaming(recorder, tracer, encoder, elem, depth - 1);
        }
        encoder.end_compound();
        return;
    }
    if RB_INTEGER_TYPE_P(val) {
        match ruby_integer_to_i64(val) {
            Some(i) => encoder.write_int(i, recorder.int_type_id),
            None => {
                // Outside the machine word.  The value stays VISIBLE as its
                // decimal text instead of aborting the recording — see
                // `ruby_integer_to_i64` for what "aborting" used to mean.
                let text = value_to_string_exception_safe(recorder, val);
                let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Raw, "Integer");
                encoder.write_raw(&text, type_id);
            }
        }
        return;
    }
    if RB_FLOAT_TYPE_P(val) {
        let f = rb_num2dbl(val);
        let type_id = if recorder.float_type_id == NONE_TYPE_ID {
            let id = TraceWriter::ensure_type_id(tracer, TypeKind::Float, "Float");
            recorder.float_type_id = id;
            id
        } else {
            recorder.float_type_id
        };
        encoder.write_float(f, type_id);
        return;
    }
    if RB_SYMBOL_P(val) {
        let text = cstr_to_string(rb_id2name(rb_sym2id(val))).unwrap_or_default();
        encoder.write_string(&text, recorder.symbol_type_id);
        return;
    }
    if RB_TYPE_P(val, rb_sys::ruby_value_type::RUBY_T_STRING) {
        let text = rstring_lossy(val);
        encoder.write_string(&text, recorder.string_type_id);
        return;
    }
    if RB_TYPE_P(val, rb_sys::ruby_value_type::RUBY_T_HASH) {
        let pairs = rb_funcall(val, recorder.id.to_a, 0);
        let len = RARRAY_LEN(pairs) as usize;
        let seq_type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Seq, "Hash");
        encoder.begin_sequence(seq_type_id, len);
        for i in 0..len {
            let pair = ruby_array_entry(pairs, i);
            if !RB_TYPE_P(pair, rb_sys::ruby_value_type::RUBY_T_ARRAY) || RARRAY_LEN(pair) < 2 {
                // Emit none for malformed pairs to preserve element count.
                encoder.write_none(recorder.error_type_id);
                continue;
            }
            let key = ruby_array_entry(pair, 0);
            let val_elem = ruby_array_entry(pair, 1);
            // Encode each pair as a 2-element tuple with fields "k" and "v",
            // matching the struct_value("Pair", ...) encoding in the legacy path.
            let pair_type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Tuple, "Pair");
            encoder.begin_tuple(pair_type_id, 2);
            encode_ruby_value_streaming(recorder, tracer, encoder, key, depth - 1);
            encode_ruby_value_streaming(recorder, tracer, encoder, val_elem, depth - 1);
            encoder.end_compound();
        }
        encoder.end_compound();
        return;
    }
    if rb_obj_is_kind_of(val, rb_cThread) != 0 {
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Tuple, "Thread");
        encoder.begin_tuple(type_id, 0);
        encoder.end_compound();
        return;
    }
    if rb_obj_is_kind_of(val, rb_cRange) != 0 {
        let begin_val = rb_funcall(val, recorder.id.begin, 0);
        let end_val = rb_funcall(val, recorder.id.end, 0);
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Tuple, "Range");
        encoder.begin_tuple(type_id, 2);
        encode_ruby_value_streaming(recorder, tracer, encoder, begin_val, depth - 1);
        encode_ruby_value_streaming(recorder, tracer, encoder, end_val, depth - 1);
        encoder.end_compound();
        return;
    }
    if NIL_P(recorder.set_class) && rb_const_defined(rb_cObject, recorder.id.set_const) != 0 {
        recorder.set_class = rb_const_get(rb_cObject, recorder.id.set_const);
    }
    if !NIL_P(recorder.set_class) && rb_obj_is_kind_of(val, recorder.set_class) != 0 {
        let arr = rb_funcall(val, recorder.id.to_a, 0);
        if RB_TYPE_P(arr, rb_sys::ruby_value_type::RUBY_T_ARRAY) {
            let len = RARRAY_LEN(arr) as usize;
            let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Seq, "Set");
            encoder.begin_sequence(type_id, len);
            for i in 0..len {
                let elem = ruby_array_entry(arr, i);
                encode_ruby_value_streaming(recorder, tracer, encoder, elem, depth - 1);
            }
            encoder.end_compound();
            return;
        }
    }
    if rb_obj_is_kind_of(val, rb_cTime) != 0 {
        let sec = rb_funcall(val, recorder.id.to_i, 0);
        let nsec = rb_funcall(val, recorder.id.nsec, 0);
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Tuple, "Time");
        encoder.begin_tuple(type_id, 2);
        encode_ruby_value_streaming(recorder, tracer, encoder, sec, depth - 1);
        encode_ruby_value_streaming(recorder, tracer, encoder, nsec, depth - 1);
        encoder.end_compound();
        return;
    }
    if rb_obj_is_kind_of(val, rb_cRegexp) != 0 {
        let src = rb_funcall(val, recorder.id.source, 0);
        let opts = rb_funcall(val, recorder.id.options, 0);
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Tuple, "Regexp");
        encoder.begin_tuple(type_id, 2);
        encode_ruby_value_streaming(recorder, tracer, encoder, src, depth - 1);
        encode_ruby_value_streaming(recorder, tracer, encoder, opts, depth - 1);
        encoder.end_compound();
        return;
    }
    if rb_obj_is_kind_of(val, rb_cStruct) != 0 {
        let class_name =
            cstr_to_string(rb_obj_classname(val)).unwrap_or_else(|| "Struct".to_string());
        let members = rb_funcall(val, recorder.id.members, 0);
        let values = rb_funcall(val, recorder.id.values, 0);
        if !RB_TYPE_P(members, rb_sys::ruby_value_type::RUBY_T_ARRAY)
            || !RB_TYPE_P(values, rb_sys::ruby_value_type::RUBY_T_ARRAY)
        {
            let text = value_to_string_exception_safe(recorder, val);
            let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Raw, &class_name);
            encoder.write_raw(&text, type_id);
            return;
        }
        let len = RARRAY_LEN(values) as usize;
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Tuple, &class_name);
        encoder.begin_tuple(type_id, len);
        for i in 0..len {
            let value = ruby_array_entry(values, i);
            encode_ruby_value_streaming(recorder, tracer, encoder, value, depth - 1);
        }
        encoder.end_compound();
        return;
    }
    if NIL_P(recorder.open_struct_class)
        && rb_const_defined(rb_cObject, recorder.id.open_struct_const) != 0
    {
        recorder.open_struct_class = rb_const_get(rb_cObject, recorder.id.open_struct_const);
    }
    if !NIL_P(recorder.open_struct_class) && rb_obj_is_kind_of(val, recorder.open_struct_class) != 0
    {
        let h = rb_funcall(val, recorder.id.to_h, 0);
        encode_ruby_value_streaming(recorder, tracer, encoder, h, depth - 1);
        return;
    }
    let class_name = cstr_to_string(rb_obj_classname(val)).unwrap_or_else(|| "Object".to_string());
    // Generic object: encode instance variables as a tuple.
    let ivars = rb_funcall(val, recorder.id.instance_variables, 0);
    if !RB_TYPE_P(ivars, rb_sys::ruby_value_type::RUBY_T_ARRAY) {
        let text = value_to_string_exception_safe(recorder, val);
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Raw, &class_name);
        encoder.write_raw(&text, type_id);
        return;
    }
    let len = RARRAY_LEN(ivars) as usize;
    if len > 0 {
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Tuple, &class_name);
        encoder.begin_tuple(type_id, len);
        for i in 0..len {
            let sym = ruby_array_entry(ivars, i);
            let value = rb_funcall(val, recorder.id.instance_variable_get, 1, sym);
            encode_ruby_value_streaming(recorder, tracer, encoder, value, depth - 1);
        }
        encoder.end_compound();
        return;
    }
    // A successfully inspected Proc with no instance variables has the same
    // empty object state as the pure recorder. Stream the Struct in place so
    // enclosing arrays/arguments retain their previously encoded siblings.
    if rb_obj_is_kind_of(val, rb_cProc) != 0 {
        let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Struct, &class_name);
        encoder.begin_struct(type_id, 0);
        encoder.end_compound();
        return;
    }
    let text = value_to_string_exception_safe(recorder, val);
    let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Raw, &class_name);
    encoder.write_raw(&text, type_id);
}

/// Type name recorded for a value the recorder could not inspect.
const ENCODING_ERROR_TYPE: &str = "CodeTracerEncodingError";

/// Repr recorded in place of a value whose inspection raised.
const ENCODING_ERROR_MESSAGE: &str = "<codetracer: inspecting this value raised a Ruby exception>";

/// CBOR bytes to record in place of a value the recorder could not read.
///
/// The value is lost but the SLOT is not: an explicit error record keeps the
/// variable visible (and says why it has no value) rather than dropping it,
/// which in a trace is indistinguishable from the variable never existing.
unsafe fn encode_encoding_failure(
    tracer: &mut dyn TraceWriter,
    encoder: &mut StreamingValueEncoder,
) -> Vec<u8> {
    // `reset` clears the buffer AND the nesting stack — which matters here,
    // because an aborted walk may have left a sequence or tuple open.
    encoder.reset();
    let type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Error, ENCODING_ERROR_TYPE);
    encoder.write_error(ENCODING_ERROR_MESSAGE, type_id);
    encoder.get_bytes_copy()
}

/// Encode a single Ruby value to CBOR bytes, resetting the encoder first.
/// Returns a copy of the CBOR bytes suitable for passing to
/// `register_variable_cbor` or `register_return_cbor`.
///
/// The walk runs under [`protect`]: `encode_ruby_value_streaming` calls into
/// Ruby at roughly twenty sites (`to_a`, `begin`, `end`, `members`, `values`,
/// `to_h`, `source`, `options`, `to_i`, `nsec`, `instance_variables`,
/// `instance_variable_get`, `to_s`, ...), all of which a user class may define
/// and any of which may raise.  Protecting HERE, one level above the recursive
/// walk, keeps a single hostile object from costing more than its own value —
/// the enclosing [`GuardedTracer::with`] would otherwise abandon the rest of
/// the event.
unsafe fn encode_ruby_value_to_cbor(
    recorder: &mut RecorderData,
    tracer: &mut dyn TraceWriter,
    encoder: &mut StreamingValueEncoder,
    val: VALUE,
) -> Vec<u8> {
    encoder.reset();
    let encoded = protect(|| {
        encode_ruby_value_streaming(recorder, tracer, encoder, val, MAX_STREAMING_DEPTH)
    });
    if encoded.is_err() {
        return encode_encoding_failure(tracer, encoder);
    }
    encoder.get_bytes_copy()
}

/// Streaming variant of `record_variables`. Encodes Ruby local variables
/// directly to CBOR bytes and registers them via `register_variable_cbor`,
/// avoiding intermediate `ValueRecord` tree allocations.
unsafe fn record_variables_streaming(
    recorder: &mut RecorderData,
    tracer: &mut dyn TraceWriter,
    encoder: &mut StreamingValueEncoder,
    binding: VALUE,
) {
    let Ok(vars) = protect(|| rb_funcall(binding, recorder.id.local_variables, 0)) else {
        if debug_enabled() {
            eprintln!("codetracer-ruby-recorder: Binding#local_variables raised");
        }
        return;
    };
    if !RB_TYPE_P(vars, rb_sys::ruby_value_type::RUBY_T_ARRAY) {
        if debug_enabled() {
            eprintln!("codetracer-ruby-recorder: local_variables returned a non-array");
        }
        return;
    }
    let len = RARRAY_LEN(vars) as usize;
    if debug_enabled() {
        eprintln!("codetracer-ruby-recorder: recording {len} local variables");
    }
    for i in 0..len {
        let sym = ruby_array_entry(vars, i);
        let name = cstr_to_string(rb_id2name(rb_sym2id(sym))).unwrap_or_default();
        if debug_enabled() {
            eprintln!("codetracer-ruby-recorder: local {name}");
        }
        // `Binding#local_variable_get` is ordinary Ruby dispatch and can be
        // overridden; the variable stays in the trace as an error record when
        // it raises, so the step does not silently lose a name.
        let cbor = match protect(|| rb_funcall(binding, recorder.id.local_variable_get, 1, sym)) {
            Ok(value) => encode_ruby_value_to_cbor(recorder, tracer, encoder, value),
            Err(RubyRaised) => encode_encoding_failure(tracer, encoder),
        };
        if debug_enabled() {
            eprintln!(
                "codetracer-ruby-recorder: register local {name} cbor_len={}",
                cbor.len()
            );
        }
        TraceWriter::register_variable_cbor(tracer, &name, &cbor);
    }
}

// Legacy record_variables has been removed — replaced by
// record_variables_streaming.

/// The parameters of a call being entered: the `CallRecord.args` entries,
/// and each parameter's `(name, CBOR)` pair, which the caller registers as a
/// step variable once the callee's entry step is open.
#[derive(Default)]
struct CallParams {
    args: Vec<FullValueRecord>,
    values: Vec<(String, Vec<u8>)>,
}

/// Streaming variant of parameter collection. Encodes each parameter value
/// directly to CBOR bytes using the streaming encoder and stages it on the
/// writer's pending-call-args buffer (`register_call_arg`).
///
/// It deliberately does NOT register the values as step variables. When the
/// `:call` hook runs, the writer's pending step is still the CALLER's
/// call-site line, and a variable registered now would attach to that
/// caller step. The returned `values` are registered by the caller after
/// `register_call` and the callee's entry `register_step`, so they land on
/// the callee's first step, where the parameters are in scope.
unsafe fn collect_call_params_streaming(
    recorder: &mut RecorderData,
    tracer: &mut dyn TraceWriter,
    encoder: &mut StreamingValueEncoder,
    binding: VALUE,
    defined_class: VALUE,
    mid: ID,
) -> CallParams {
    let method_sym = rb_id2sym(mid);
    if NIL_P(defined_class) || rb_method_boundp(defined_class, mid, 0) == 0 {
        return CallParams::default();
    }
    // `Module#instance_method` and `Method#parameters` are both overridable
    // Ruby dispatch; without the parameter list there are simply no args to
    // record, so a raise degrades to an argument-less call record.
    let Ok(params_ary) = protect(|| {
        let method_obj = rb_funcall(defined_class, recorder.id.instance_method, 1, method_sym);
        rb_funcall(method_obj, recorder.id.parameters, 0)
    }) else {
        return CallParams::default();
    };
    if !RB_TYPE_P(params_ary, rb_sys::ruby_value_type::RUBY_T_ARRAY) {
        return CallParams::default();
    }
    let params_len = RARRAY_LEN(params_ary) as usize;
    let mut result = CallParams {
        args: Vec::with_capacity(params_len),
        values: Vec::with_capacity(params_len),
    };
    for i in 0..params_len {
        let pair = ruby_array_entry(params_ary, i);
        if !RB_TYPE_P(pair, rb_sys::ruby_value_type::RUBY_T_ARRAY) || RARRAY_LEN(pair) < 2 {
            continue;
        }
        let name_sym = ruby_array_entry(pair, 1);
        if NIL_P(name_sym) {
            continue;
        }
        if let Some(name) = cstr_to_string(rb_id2name(rb_sym2id(name_sym))) {
            let cbor = match protect(|| {
                rb_funcall(binding, recorder.id.local_variable_get, 1, name_sym)
            }) {
                Ok(value) => encode_ruby_value_to_cbor(recorder, tracer, encoder, value),
                Err(RubyRaised) => encode_encoding_failure(tracer, encoder),
            };
            // Stage the CBOR bytes on the writer's pending-call-args
            // buffer so the next `register_call` attaches them to the
            // call record's `args` field.  Without this the CTFS call
            // record has empty `args` and the frontend's calltrace pane
            // renders calls as `f()` instead of `f(name=value)`.
            TraceWriter::register_call_arg(tracer, &name, &cbor);
            let var_id = TraceWriter::ensure_variable_id(tracer, &name);
            // We still need a ValueRecord for FullValueRecord in CallRecord.args.
            // Use a lightweight None sentinel — the CBOR data is staged above
            // and the reader will use CBOR for the actual value.
            result.args.push(FullValueRecord {
                variable_id: var_id,
                value: ValueRecord::None {
                    type_id: recorder.error_type_id,
                },
            });
            result.values.push((name, cbor));
        }
    }
    result
}

// Legacy collect_parameter_values / register_parameter_values have been
// removed — replaced by collect_call_params_streaming.

unsafe fn record_event(tracer: &mut dyn TraceWriter, path: &str, line: i64, content: &str) {
    TraceWriter::register_step(tracer, Path::new(path), Line(line));
    TraceWriter::register_special_event(tracer, EventLogKind::Write, "", content)
}

unsafe extern "C" fn initialize(self_val: VALUE, out_dir: VALUE, format: VALUE) -> VALUE {
    let recorder_ptr = get_recorder(self_val);
    let recorder = &mut *recorder_ptr;

    // CTFS-only (no JSON or binary output).  The second
    // positional argument is preserved for backward FFI compatibility
    // (Ruby's `rb_define_method` registered this method with arity 2)
    // but only `:ctfs` / `:ct` are accepted.  Any other format symbol
    // raises a clear error so callers cannot silently ask for JSON or
    // binary and believe they got it.  Use `ct print` (shipped with
    // codetracer-trace-format-nim) to convert the produced *.ct bundle
    // into JSON or human-readable text.
    if !NIL_P(format) && RB_SYMBOL_P(format) {
        let name = cstr_to_string(rb_id2name(rb_sym2id(format))).unwrap_or_default();
        match name.as_str() {
            "ctfs" | "ct" => {}
            _ => rb_raise(
                rb_eIOError,
                c"codetracer-ruby-recorder is CTFS-only; use `ct print` to convert the trace."
                    .as_ptr() as *const c_char,
            ),
        }
    }

    // Both failure paths below raise, so both must run with no lock held.
    let path_str = match rstring_checked(out_dir) {
        Ok(path_str) => path_str,
        Err(e) => raise_io_error(&format!("Invalid UTF-8 in path: {e}")),
    };
    let writer = match begin_trace(Path::new(&path_str)) {
        Ok(writer) => writer,
        Err(e) => raise_io_error(&format!("Failed to begin trace: {e}")),
    };

    recorder.tracer = GuardedTracer::new(writer);
    recorder.out_dir = path_str;
    let data = &mut recorder.data;
    let _ = recorder.tracer.with(|tracer| {
        // pre-register common types to match the pure Ruby tracer
        data.int_type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Int, "Integer");
        data.string_type_id = TraceWriter::ensure_type_id(tracer, TypeKind::String, "String");
        data.bool_type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Bool, "Bool");
        data.float_type_id = NONE_TYPE_ID;
        data.symbol_type_id = TraceWriter::ensure_type_id(tracer, TypeKind::String, "Symbol");
        data.error_type_id = TraceWriter::ensure_type_id(tracer, TypeKind::Error, "No type");
        let func_id =
            TraceWriter::ensure_function_id(tracer, "<top-level>", Path::new(""), Line(1));
        // Use register_call (not add_event) — the NimTraceWriter
        // backing the CTFS multi-stream output silently drops
        // TraceLowLevelEvent variants since it does not maintain
        // an in-memory event buffer.  register_call is the
        // canonical FFI hook that emits the Call record.
        TraceWriter::register_call(tracer, func_id, vec![]);
    });

    Qnil.into()
}

unsafe extern "C" fn flush_trace(self_val: VALUE) -> VALUE {
    let recorder_ptr = get_recorder(self_val);
    let recorder = &mut *recorder_ptr;

    // The outcome is computed under the lock and RAISED after it is released.
    // `rb_raise` longjmps, so raising with the guard still live would leave the
    // tracer locked forever — the very failure mode this function is usually
    // the first to hit (see the `tracer_lock` module docs).
    let flushed = recorder
        .tracer
        .with(|tracer| flush_to_dir(tracer).map_err(|e| e.to_string()));
    match flushed {
        Ok(Ok(())) => {}
        Ok(Err(message)) => raise_io_error(&format!("Failed to flush trace: {message}")),
        Err(RubyRaised) => raise_io_error("Failed to flush trace: interrupted by a Ruby exception"),
    }

    if std::env::var("CODETRACER_MANAGED_UPLOAD_URL")
        .ok()
        .filter(|value| !value.trim().is_empty())
        .is_some()
    {
        if let Err(e) = codetracer_ctfs::trace_storage::upload_materialized_artifacts_from_env(
            Path::new(&recorder.out_dir),
            "ruby",
        ) {
            raise_io_error(&format!(
                "Failed to upload materialized trace: {}",
                e.message
            ));
        }
    }

    Qnil.into()
}

unsafe extern "C" fn record_event_api(
    self_val: VALUE,
    path: VALUE,
    line: VALUE,
    content: VALUE,
) -> VALUE {
    let recorder = &mut *get_recorder(self_val);
    if recorder.data.in_event_hook {
        return Qnil.into();
    }
    // Every Ruby->Rust conversion happens BEFORE the tracer lock is taken (the
    // `register_span_api` pattern).  `content` is whatever the traced program
    // passed to `puts` / `p` / `print`, so `to_s` here is arbitrary user code:
    // it can raise — which with a live guard is a wedge — and it can execute
    // traced lines, which would re-enter the event hook and self-deadlock on
    // the non-reentrant tracer lock.  `in_event_hook` closes the second door
    // while the conversions run.
    recorder.data.in_event_hook = true;
    let path_string = rstring_checked_or_empty(path);
    let line_num = ruby_integer_to_i64(line).unwrap_or(0);
    let content_str = value_to_string_exception_safe(&recorder.data, content);
    let _ = recorder
        .tracer
        .with(|tracer| record_event(tracer, &path_string, line_num, &content_str));
    recorder.data.in_event_hook = false;
    Qnil.into()
}

/// Raw-argument callback (Ruby will call it when we set
/// `RUBY_EVENT_HOOK_FLAG_RAW_ARG`).
///
/// C prototype:
/// ```c
/// void (*)(VALUE data, rb_trace_arg_t *arg);
/// ```
unsafe extern "C" fn event_hook_raw(data: VALUE, arg: *mut rb_trace_arg_t) {
    if arg.is_null() {
        return;
    }

    let recorder = &mut *get_recorder(data);
    if !recorder.data.active {
        return;
    }

    if recorder.data.in_event_hook {
        return;
    }
    // Armed for the whole callback, including the parts that run Ruby: it is
    // what stops user code executed by the encoder (`to_a`, `to_s`, ...) from
    // re-entering here and deadlocking on the non-reentrant tracer lock.
    recorder.data.in_event_hook = true;
    handle_traced_event(recorder, arg);
    // Reached on EVERY path now, including the one where Ruby raised inside
    // the encoder: `GuardedTracer::with` returns normally after a raise.  A
    // raise used to skip this assignment, leaving the recorder permanently
    // convinced it was still inside a hook — i.e. silently deaf for the rest
    // of the run, on top of the wedged lock.
    recorder.data.in_event_hook = false;
}

/// The function name of a method's frame: `Class#method`, or the bare method
/// name when the receiver's class is `Object` (top-level methods).
///
/// `rb_obj_classname` reports the real class without dispatching, so an
/// object that overrides `#class` cannot change the name.
unsafe fn method_frame_name(self_val: VALUE, mid: ID) -> String {
    let class_name =
        cstr_to_string(rb_obj_classname(self_val)).unwrap_or_else(|| "Object".to_string());
    let name = cstr_to_string(rb_id2name(mid)).unwrap_or_default();
    if class_name == "Object" {
        name
    } else {
        format!("{class_name}#{name}")
    }
}

/// The function name of a block's frame, following MRI's own label for it:
/// `block in <enclosing method>`, with the method named the way
/// [`method_frame_name`] names that method's own frame (`block in
/// apply_twice`, `block in Greeter#greet`), and `block in <main>` at the top
/// level (`<class:Name>` / `<module:Name>` in a class or module body).
///
/// For a `b_call`, `rb_tracearg_method_id` is the id of the method the block
/// is lexically in, and nil outside any method.  MRI also counts nesting
/// (`block (2 levels) in m`); that is not reproduced, so a block nested in
/// another block of the same method shares its name.  The pure-Ruby oracle's
/// `block_frame_name` builds the same names.
unsafe fn block_frame_name(data: &RecorderData, arg: *mut rb_trace_arg_t) -> String {
    let self_val = rb_tracearg_self(arg);
    let mid_sym = rb_tracearg_method_id(arg);
    if !NIL_P(mid_sym) {
        return format!(
            "block in {}",
            method_frame_name(self_val, rb_sym2id(mid_sym))
        );
    }
    let is_class = RB_TYPE_P(self_val, rb_sys::ruby_value_type::RUBY_T_CLASS);
    let is_module = RB_TYPE_P(self_val, rb_sys::ruby_value_type::RUBY_T_MODULE);
    if self_val == data.main_receiver || !(is_class || is_module) {
        return "block in <main>".to_string();
    }
    let kind = if is_class { "class" } else { "module" };
    let name = rb_mod_name(self_val);
    let text = if NIL_P(name) {
        protect(|| rstring_lossy(rb_any_to_s(self_val))).unwrap_or_default()
    } else {
        rstring_lossy(name)
    };
    format!("block in <{kind}:{text}>")
}

/// Whether the frame the current event belongs to is a block's.
///
/// For a `call` event that means the method is implemented by a block
/// (`define_method`).  MRI fires `call` and then `b_call` for such a
/// method's single frame, so the `b_call` must not open a second frame.
/// `rb_profile_frames(0, ..)` is the topmost Ruby frame, which during an
/// event hook is the traced one, and its label is MRI's frame label (`block
/// in <class:Greeter>` for such a method, the method's name for a `def`).
/// The pure-Ruby oracle applies the same test to `caller_locations`' label.
unsafe fn frame_is_block() -> bool {
    let mut frame: VALUE = Qnil.into();
    let mut line: c_int = 0;
    if rb_profile_frames(0, 1, &mut frame, &mut line) < 1 {
        return false;
    }
    let label = rb_profile_frame_label(frame);
    if NIL_P(label) || !RB_TYPE_P(label, rb_sys::ruby_value_type::RUBY_T_STRING) {
        return false;
    }
    // Compared in place: this runs on every `call`, and the label is a
    // T_STRING, so its buffer is read directly with no allocation.
    const PREFIX: &[u8] = b"block ";
    let ptr = RSTRING_PTR(label) as *const u8;
    let len = RSTRING_LEN(label) as usize;
    !ptr.is_null() && len >= PREFIX.len() && std::slice::from_raw_parts(ptr, PREFIX.len()) == PREFIX
}

/// The exit of a method or block frame: a step on the line it returns from,
/// its return value, and the return that closes the frame.
unsafe fn register_frame_return(
    data: &mut RecorderData,
    writer: &mut dyn TraceWriter,
    encoder: &mut StreamingValueEncoder,
    arg: *mut rb_trace_arg_t,
    path: &str,
    line: i64,
) {
    TraceWriter::register_step(writer, Path::new(path), Line(line));
    let ret = rb_tracearg_return_value(arg);
    let cbor = encode_ruby_value_to_cbor(data, writer, encoder, ret);
    TraceWriter::register_variable_cbor(writer, "<return_value>", &cbor);
    TraceWriter::register_return_cbor(writer, &cbor);
}

/// The body of the event hook, with `in_event_hook` already armed.
///
/// Split out so the flag is restored on exactly one path.  Every early return
/// here is a filter decision, not an error.
unsafe fn handle_traced_event(recorder: &mut Recorder, arg: *mut rb_trace_arg_t) {
    // The filters run BEFORE the tracer is locked.  None of them needs the
    // writer, and the cheapest way to keep Ruby out from under the lock is to
    // do as much as possible outside it.
    let ev: rb_event_flag_t = rb_tracearg_event_flag(arg);
    let path = rstring_checked_or_empty(rb_tracearg_path(arg));
    let line = ruby_integer_to_i64(rb_tracearg_lineno(arg)).unwrap_or(0);
    if should_ignore_path(&path) || should_ignore_receiver(arg) {
        return;
    }

    // `rb_thread_current()` is what `Thread.current` evaluates to — the same
    // number `current_thread_id` reports, so span thread coordinates keep
    // matching the thread-switch events.  It replaces an `rb_eval_string`,
    // which compiled and executed a Ruby snippet on every single traced event:
    // arbitrary Ruby under the lock (so, a raise away from a wedge) and by far
    // the most expensive thing in this callback.
    let thread_id: u64 = rb_thread_current();

    // From here on the writer is needed, so the tracer is locked — and
    // everything that touches it runs inside `with`, which is the only place a
    // Ruby exception can be raised without stranding the lock.
    let Recorder {
        tracer,
        data,
        streaming_encoder,
        ..
    } = recorder;
    let _ = tracer.with(|writer| {
        let thread_changed = data.last_thread_id != Some(thread_id);
        if thread_changed {
            // Use the dedicated `register_thread_switch` entry point: the previous
            // `TraceWriter::add_event(TraceLowLevelEvent::ThreadSwitch(...))` call
            // dispatched into a silent no-op on the Nim multi-stream backend, so
            // every thread-switch was lost.  See codetracer-trace-format-nim's
            // `registerThreadSwitch` proc for the multi-stream lowering, and the
            // headless Rust tests in
            // `codetracer-trace-format/codetracer_trace_writer_nim/tests/thread_events.rs`
            // for the round-trip verification.
            TraceWriter::register_thread_switch(writer, thread_id);
            data.last_thread_id = Some(thread_id);
        }

        let encoder = &mut *streaming_encoder;
        // Only the event right after a `define_method` method's `call` (its
        // own `b_call`) may consume this; any other event clears it.
        let bmethod_body = std::mem::replace(&mut data.bmethod_call_pending, false);

        if (ev & RUBY_EVENT_LINE) != 0 {
            let binding = rb_tracearg_binding(arg);
            if debug_enabled() {
                eprintln!(
                    "codetracer-ruby-recorder: LINE {path}:{line} binding={}",
                    if NIL_P(binding) { "nil" } else { "present" }
                );
            }
            TraceWriter::register_step(writer, Path::new(&path), Line(line));
            if !NIL_P(binding) {
                record_variables_streaming(data, writer, encoder, binding);
            }
        } else if (ev & RUBY_EVENT_CALL) != 0 {
            let binding = rb_tracearg_binding(arg);

            let self_val = rb_tracearg_self(arg);
            let mid_sym = rb_tracearg_callee_id(arg);
            let mid = rb_sym2id(mid_sym);
            // `rb_obj_class` rather than `rb_funcall(self, :class)`: the C API
            // reports the real class without dispatching, so an object that
            // overrides `#class` (to raise, or to lie) cannot derail the call
            // record.
            let defined_class = rb_obj_class(self_val);

            let params = if NIL_P(binding) {
                CallParams::default()
            } else {
                collect_call_params_streaming(data, writer, encoder, binding, defined_class, mid)
            };

            // Encode `self` via streaming encoder.
            let class_name =
                cstr_to_string(rb_obj_classname(self_val)).unwrap_or_else(|| "Object".to_string());
            let receiver_text = protect(|| {
                if self_val == data.main_receiver {
                    "main".to_string()
                } else {
                    let text = if RB_TYPE_P(self_val, rb_sys::ruby_value_type::RUBY_T_CLASS)
                        || RB_TYPE_P(self_val, rb_sys::ruby_value_type::RUBY_T_MODULE)
                    {
                        let name = rb_mod_name(self_val);
                        if NIL_P(name) {
                            rb_any_to_s(self_val)
                        } else {
                            name
                        }
                    } else {
                        rb_any_to_s(self_val)
                    };
                    rstring_lossy(text)
                }
            });
            let self_cbor = match receiver_text {
                Ok(text) => {
                    let self_type = TraceWriter::ensure_type_id(writer, TypeKind::Raw, &class_name);
                    encoder.reset();
                    encoder.write_raw(&text, self_type);
                    encoder.get_bytes_copy()
                }
                Err(_) => encode_encoding_failure(writer, encoder),
            };
            // Stage `self` as a call arg so the frontend's calltrace pane
            // can render the receiver alongside the method name (matches the
            // Ruby convention of method calls being dispatched on a
            // receiver).  It is registered as a step variable below, after
            // the callee's entry step is open.
            TraceWriter::register_call_arg(writer, "self", &self_cbor);

            let self_var_id = TraceWriter::ensure_variable_id(writer, "self");
            let self_arg = FullValueRecord {
                variable_id: self_var_id,
                value: ValueRecord::None {
                    type_id: data.error_type_id,
                },
            };
            let CallParams {
                args: param_args,
                values: param_values,
            } = params;
            let mut args = vec![self_arg];
            args.extend(param_args);
            let name = method_frame_name(self_val, mid);
            let fid = TraceWriter::ensure_function_id(writer, &name, Path::new(&path), Line(line));
            // Call-entry ordering (CTFS frame attribution): `register_call`
            // FIRST, then the callee's definition-line step, then the
            // callee's variables.
            //
            // `MultiStreamTraceWriter.registerCall` flushes the pending step
            // (the caller's call-site line, depth d) and records the call's
            // `entryStep` as the NEXT step written.  So:
            //   * a `register_step(def_line)` emitted BEFORE `register_call`
            //     would be flushed as a caller step at depth d, and Step Over
            //     / Reverse Step Over from the call site would stop on the
            //     callee's `def` line;
            //   * a variable registered before `register_call` would attach
            //     to the caller's call-site step, showing the callee's
            //     parameters as the caller's locals.
            // Emitting the def-line step after the call makes it the callee's
            // entry step (depth d + 1), and the variables registered after it
            // attach there, where the parameters are in scope.  The call
            // args staged above via `register_call_arg` are consumed by
            // `register_call` itself.  `add_event` is a no-op for the CTFS
            // multi-stream backend, hence `register_call`.
            TraceWriter::register_call(writer, fid, args);
            TraceWriter::register_step(writer, Path::new(&path), Line(line));
            for (param_name, param_cbor) in &param_values {
                TraceWriter::register_variable_cbor(writer, param_name, param_cbor);
            }
            TraceWriter::register_variable_cbor(writer, "self", &self_cbor);
            data.bmethod_call_pending = frame_is_block();
        } else if (ev & RUBY_EVENT_B_CALL) != 0 {
            // A block, proc or lambda runs in a frame of its own, one level
            // below the frame that invoked it, exactly like a method: a
            // debugger's Step Into from `callback.call(value)` or `yield`
            // enters it one frame deeper, and Step Over from that line does
            // not stop inside it.  Recorded in the `call` arm's order (see
            // the call-entry ordering comment there): `register_call` FIRST,
            // then the step on the block's line, which becomes the block's
            // entry step at the block's depth.
            //
            // The call carries no arguments.  The method-parameter lookup of
            // the `call` arm is keyed on a METHOD (`instance_method(mid)`),
            // and for a block `mid` is the enclosing method, whose
            // parameters are not the block's.  The block's own parameter
            // list (`TracePoint#parameters`) has no C API, so it cannot be
            // read here.  Nothing is lost: the parameters are locals of the
            // block from its first line, and every LINE step records all of
            // the block's locals, parameters included.  The pure-Ruby oracle
            // records block calls the same way.
            let frames = data.block_frames.entry(thread_id).or_default();
            frames.push(!bmethod_body);
            if !bmethod_body {
                let name = block_frame_name(data, arg);
                let fid =
                    TraceWriter::ensure_function_id(writer, &name, Path::new(&path), Line(line));
                TraceWriter::register_call(writer, fid, vec![]);
                TraceWriter::register_step(writer, Path::new(&path), Line(line));
            }
        } else if (ev & RUBY_EVENT_B_RETURN) != 0 {
            let recorded = data
                .block_frames
                .get_mut(&thread_id)
                .and_then(|frames| frames.pop())
                .unwrap_or(false);
            if recorded {
                register_frame_return(data, writer, encoder, arg, &path, line);
            }
        } else if (ev & RUBY_EVENT_RETURN) != 0 {
            register_frame_return(data, writer, encoder, arg, &path, line);
        } else if (ev & RUBY_EVENT_RAISE) != 0 {
            let exc = rb_tracearg_raised_exception(arg);
            let msg = value_to_string_exception_safe(data, exc);
            TraceWriter::register_special_event(writer, EventLogKind::Error, "", &msg);
        }
    });
}

// ---------------------------------------------------------------------------
// Request / interval spans
// ---------------------------------------------------------------------------
//
// A *span* is a bounded, labeled interval of execution — an HTTP request, a
// process, a test — appended to the container's own `spans.dat` stream, which
// the trace format defines beside the event streams.  These three
// entry points are what `CodeTracer::Rack::Middleware` calls instead of writing
// a `codetracer_spans.jsonl` sidecar, so a recorded request becomes a
// *(process, thread, step range)* coordinate INSIDE the very container the
// recorder is writing — which is what lets the Request Panel seek from a
// request row into that request's handler.
//
// They are deliberately thin: span *identity* and the request-shaped policy
// (which metadata keys, in which order, what counts as an error) live in Ruby,
// in `CodeTracer::Native` and the Rack middleware.  Only the two things Ruby
// cannot do — read the writer's step counter and append a record — are here.
//
// The `codetracer-rack` gem never calls these directly; it goes through the
// `CodeTracer::Native` facade, which is a no-op when no recording is active.

/// Intern a Ruby symbol from a runtime string.
///
/// `rb_intern!` only accepts literals, and these keys are looked up from a
/// table, so the runtime form (`rb_intern2`) is used instead.
unsafe fn ruby_symbol(name: &str) -> VALUE {
    rb_id2sym(rb_intern2(
        name.as_ptr() as *const c_char,
        name.len() as c_long,
    ))
}

/// `spec[:key]`, or `nil` when absent.
unsafe fn spec_value(spec: VALUE, key: &str) -> VALUE {
    rb_hash_aref(spec, ruby_symbol(key))
}

/// `spec[:key]` as an unsigned integer; absent / nil is 0.
///
/// 0 is the wire encoding of "unset" for every numeric span field except
/// `span_id` (which the caller validates separately), so conflating nil with
/// zero is exactly right here.
unsafe fn spec_u64(spec: VALUE, key: &str) -> u64 {
    let value = spec_value(spec, key);
    if NIL_P(value) {
        0
    } else {
        rb_num2ull(value) as u64
    }
}

/// `spec[:key]` in Ruby truthiness: only `nil` and `false` are false.
///
/// There is no "default true" here on purpose — `shares_timeline` defaults to
/// true, but that default belongs in the `CodeTracer::Native` facade with the
/// rest of the span policy, not in the FFI shim.
unsafe fn spec_bool(spec: VALUE, key: &str) -> bool {
    let value = spec_value(spec, key);
    !NIL_P(value) && value != (Qfalse as VALUE)
}

/// `spec[:key]` as a String, converting non-strings through `to_s`.
///
/// Uses the exception-safe conversion because a middleware may hand us any
/// object as a metadata value, and a `to_s` that raises must not propagate out
/// of a span registration into the application's request handling.
unsafe fn spec_string(recorder: &RecorderData, spec: VALUE, key: &str) -> String {
    let value = spec_value(spec, key);
    if NIL_P(value) {
        String::new()
    } else {
        value_to_string_exception_safe(recorder, value)
    }
}

/// `spec[:metadata]` as ordered key/value pairs.
///
/// Metadata arrives as an Array of two-element Arrays and never as a Hash:
/// metadata ORDER is part of the wire contract (consumers render the keys in
/// emission order), and while Ruby hashes happen to preserve insertion order,
/// making the ordering explicit in the type is what keeps a future refactor
/// from silently reordering the panel's columns.
unsafe fn spec_metadata(recorder: &RecorderData, spec: VALUE) -> Vec<(String, String)> {
    let array = spec_value(spec, "metadata");
    if NIL_P(array) || !RB_TYPE_P(array, rb_sys::ruby_value_type::RUBY_T_ARRAY) {
        return Vec::new();
    }
    let len = RARRAY_LEN(array) as usize;
    let mut pairs = Vec::with_capacity(len);
    for i in 0..len {
        let pair = ruby_array_entry(array, i);
        if !RB_TYPE_P(pair, rb_sys::ruby_value_type::RUBY_T_ARRAY) || RARRAY_LEN(pair) < 2 {
            continue;
        }
        let key = value_to_string_exception_safe(recorder, ruby_array_entry(pair, 0));
        let value = value_to_string_exception_safe(recorder, ruby_array_entry(pair, 1));
        pairs.push((key, value));
    }
    pairs
}

/// Raise a Ruby `IOError` carrying `message`.
///
/// `rb_raise` never returns (it `longjmp`s), so every caller must have released
/// any `MutexGuard` first: an unwinding-free non-local exit skips destructors,
/// and a still-held tracer lock would wedge every later event-hook callback.
unsafe fn raise_io_error(message: &str) -> ! {
    let text = std::ffi::CString::new(message)
        .unwrap_or_else(|_| std::ffi::CString::new("codetracer: unknown error").unwrap());
    // `rb_raise` is declared diverging in the bindings, which is why this
    // function can be `-> !` with no trailing expression.
    rb_raise(rb_eIOError, c"%s".as_ptr() as *const c_char, text.as_ptr())
}

/// The exec-stream index the NEXT recorded event will occupy — the `start_step`
/// a span opened right now must carry.
///
/// This MUST come from the writer and must never be a recorder-side count of
/// `register_step` calls.  `MultiStreamTraceWriter.stepCount` advances for every
/// exec-stream event — absolute steps, column deltas, raise / catch, thread
/// start / exit / switch — and that counter IS the step id readers walk (a
/// span's `start_step`, the Request Panel's `startGeid`).  This recorder emits
/// a thread-switch event on the first event of every thread, so a self-counted
/// index would already be wrong for the very first request.
unsafe extern "C" fn next_step_index(self_val: VALUE) -> VALUE {
    let recorder = &mut *get_recorder(self_val);
    // The tracer lock is also taken by the event hook.  Setting the re-entrancy
    // flag makes the hook return BEFORE it tries to lock, so a Ruby-level event
    // fired from inside this call cannot deadlock against us.
    let was_in_hook = recorder.data.in_event_hook;
    recorder.data.in_event_hook = true;
    let index = recorder
        .tracer
        .with(|tracer| TraceWriter::next_step_index(&*tracer))
        .unwrap_or(0);
    recorder.data.in_event_hook = was_in_hook;
    rb_ull2inum(index)
}

/// The thread id THIS RECORDER uses for the calling thread.
///
/// Not `Thread#object_id` and not an OS tid: the event hook identifies threads
/// by the `VALUE` of `Thread.current` and emits `register_thread_switch` with
/// exactly that number, so a span whose `thread_id` came from anywhere else
/// would name a thread the container has never heard of.  Reading it here is
/// what makes a span's thread coordinate resolvable against the recording's own
/// thread events.
unsafe extern "C" fn current_thread_id(_self_val: VALUE) -> VALUE {
    // `rb_thread_current()` is what `Thread.current` evaluates to, which is the
    // expression `event_hook_raw` uses for the same purpose.
    rb_ull2inum(rb_thread_current())
}

/// Append one span record to the recording's span stream.
///
/// `spec` is a Hash with symbol keys mirroring the wire record; see
/// `CodeTracer::Native.register_span`, which owns the defaults.  Returns `true`
/// on success and raises `IOError` when the writer refuses the record — a
/// middleware that believes it recorded a request must never be told it
/// succeeded when nothing was stored.
unsafe extern "C" fn register_span_api(self_val: VALUE, spec: VALUE) -> VALUE {
    let recorder = &mut *get_recorder(self_val);

    if !RB_TYPE_P(spec, rb_sys::ruby_value_type::RUBY_T_HASH) {
        raise_io_error("register_span expects a Hash with symbol keys");
    }

    let was_in_hook = recorder.data.in_event_hook;
    recorder.data.in_event_hook = true;

    // Every Ruby->Rust conversion happens BEFORE the tracer lock is taken:
    // `value_to_string_exception_safe` can call back into Ruby (`to_s`), and
    // Ruby code running while we hold the lock would re-enter the event hook.
    let span_id = spec_u64(spec, "span_id");
    let status = spec_u64(spec, "status");
    let is_open = spec_bool(spec, "is_open");
    let span = SpanRecord {
        span_id,
        parent_span_id: spec_u64(spec, "parent_span_id"),
        is_open,
        // Ruby emits INLINE spans only: the steps are in this very container.
        // The external binding exists for recorders that must write a separate
        // container per request (PHP-FPM), which this one never does.
        is_external: false,
        status: status as u8,
        start_wall_ns: spec_u64(spec, "start_wall_ns"),
        end_wall_ns: if is_open {
            0
        } else {
            spec_u64(spec, "end_wall_ns")
        },
        process_ord: spec_u64(spec, "process_ord"),
        thread_id: spec_u64(spec, "thread_id"),
        start_step: spec_u64(spec, "start_step"),
        end_step: if is_open {
            0
        } else {
            spec_u64(spec, "end_step")
        },
        external_recording: String::new(),
        external_path: String::new(),
        span_type: spec_string(&recorder.data, spec, "span_type"),
        label: spec_string(&recorder.data, spec, "label"),
        contiguous_on_one_thread: spec_bool(spec, "contiguous_on_one_thread"),
        shares_timeline: spec_bool(spec, "shares_timeline"),
        concurrent_with_siblings: spec_bool(spec, "concurrent_with_siblings"),
        metadata: spec_metadata(&recorder.data, spec),
    };

    // Validate before touching the writer so a bad record fails loudly rather
    // than being half-written.
    let validation = if span_id == 0 {
        Some("span_id must be >= 1 (0 is the wire encoding of \"no span\")".to_string())
    } else if status > u64::from(SPAN_STATUS_ERROR) {
        Some(format!(
            "invalid span status {status}; expected 0 (unknown), 1 (ok) or 2 (error)"
        ))
    } else {
        None
    };

    let outcome = if validation.is_some() {
        validation
    } else {
        match recorder
            .tracer
            .with(|tracer| TraceWriter::register_span(tracer, &span))
        {
            Ok(Ok(())) => None,
            Ok(Err(e)) => Some(format!("failed to record span: {e}")),
            Err(RubyRaised) => {
                Some("failed to record span: interrupted by a Ruby exception".to_string())
            }
        }
    };

    recorder.data.in_event_hook = was_in_hook;
    match outcome {
        // Raised only after the guard above has been dropped — see
        // `raise_io_error`.
        Some(message) => raise_io_error(&message),
        None => Qtrue.into(),
    }
}

// ---------------------------------------------------------------------------
// Correlation markers
// ---------------------------------------------------------------------------
//
// A *correlation marker* declares that a value crossed a boundary — a queue, a
// socket, an IPC channel — so a debugger can pair the `send` side with the
// `recv` side and a consumer can ask "does this recording cover span X?"
// without decoding the event stream.  The programmatic API below is the only
// way to author a marker AT RECORD TIME; markers written as source comments
// are a replay-time mechanism and are not indexed while recording.
//
// **Nothing about what a marker IS lives here.**  The `MarkerPayload` document,
// the label-interning table and the `corrmark.ns` index are built once, in the
// shared writer library, precisely so that ~20 CTFS recorders cannot drift into
// writing payloads that are *unreadable* rather than merely degraded.
// These entry points marshal arguments and nothing else.
//
// Three properties are load-bearing and are the reason this code is shaped like
// `register_span_api` rather than like the obvious thing:
//
// * **No step is minted**.  The marker attaches to the enclosing step.
//   That is the writer's behaviour, not ours — we simply do not call
//   `register_step` — and `test/test_correlation_markers.rb` pins it by
//   recording the same program with and without markers and comparing step
//   counts.
// * **Every Ruby value is stringified BEFORE the tracer lock is taken**.
//   `key:` is whatever the traced program passed, so rendering it is
//   arbitrary user code: it may raise — which with a live `MutexGuard` wedges
//   the process forever (see the `tracer_lock` module docs) — and it may execute
//   traced lines, which would re-enter the event hook and self-deadlock on the
//   non-reentrant lock.  `in_event_hook` closes the second door while the
//   conversions run and is restored on EVERY path.
// * **Pointer + length, never a C string**.  A Ruby String may legally
//   contain a NUL byte and `rb_string_value_cstr` RAISES on one — a known wedge.
//   `value_to_string_exception_safe` reads the string's buffer directly, and the
//   shared library's entry points take a length, so the byte survives into the
//   payload (as ` `) instead of truncating the key or hanging the process.

/// A Ruby Integer as a `u64`, or `None` when it is absent or Ruby refused.
///
/// `rb_num2ull` RAISES — `RangeError` for a negative or oversized Integer,
/// `TypeError` for a non-numeric — and a raise here `longjmp`s straight out of
/// the entry point, skipping the `in_event_hook` restore and leaving the
/// recorder permanently convinced it is inside a hook (i.e. silently deaf).
/// [`protect`] turns that into a `None` the caller can default.
unsafe fn ruby_integer_to_u64(val: VALUE) -> Option<u64> {
    if NIL_P(val) {
        return None;
    }
    protect(|| rb_num2ull(val) as u64).ok()
}

/// The marshalled form of a `mark_correlation` spec Hash.
///
/// Every field is an owned Rust `String` by the time this exists, which is the
/// point: it is constructed OUTSIDE the tracer lock and used inside it, so no
/// Ruby code can run while the writer is held.
struct MarkerSpec {
    direction: String,
    boundary: String,
    key_value: String,
    show_value: String,
    description: String,
    key_text: String,
    show_text: String,
    /// A previously interned label id.  `Some` selects the by-id path, which
    /// is the primary one: a caller hoists `ensure_marker_id` out of
    /// its hot path so the per-crossing call does no string lookup.
    marker_id: Option<u64>,
}

/// Intern a correlation-marker boundary label and return its id.
///
/// Returns the id as an Integer, or `nil` when it could not be interned —
/// because the writer refused, or because Ruby raised while rendering `label`.
/// `nil` rather than an exception on purpose: a marker is an annotation a
/// program makes about itself, and a recorder that aborted the traced program
/// because it could not annotate it would be worse than one that recorded
/// nothing.  The caller's fallback is the string-label path, which costs a
/// lookup per crossing but still writes a correct marker.
unsafe extern "C" fn ensure_marker_id_api(self_val: VALUE, label: VALUE) -> VALUE {
    let recorder = &mut *get_recorder(self_val);

    let was_in_hook = recorder.data.in_event_hook;
    recorder.data.in_event_hook = true;

    // Rendered before the lock — `label` may be any object, so `to_s` here is
    // arbitrary user code.
    let label_string = value_to_string_exception_safe(&recorder.data, label);
    let interned = recorder
        .tracer
        .with(|tracer| TraceWriter::ensure_marker_id(tracer, &label_string));

    recorder.data.in_event_hook = was_in_hook;

    match interned {
        Ok(Ok(id)) => rb_ull2inum(id),
        Ok(Err(e)) => {
            if debug_enabled() {
                eprintln!("codetracer-ruby-recorder: could not intern marker label: {e}");
            }
            Qnil.into()
        }
        Err(RubyRaised) => Qnil.into(),
    }
}

/// Declare that a value crossed a boundary.
///
/// `spec` is a Hash with symbol keys — `direction`, `boundary`, `key_value`,
/// and optionally `show_value`, `description`, `key_text`, `show_text` and
/// `marker_id`; `CodeTracer::Native` owns the public spelling and the defaults.
///
/// Returns `true` when the marker was recorded and `false` when the writer
/// refused it or Ruby raised while rendering one of the values.  It does NOT
/// raise, for the reason given on [`ensure_marker_id_api`]: this call sits in
/// the traced program's own control flow, unlike `register_span`, which a
/// middleware makes on the program's behalf.  A refusal is reported on stderr
/// under `CODETRACER_RUBY_RECORDER_DEBUG`, so a `false` is diagnosable rather
/// than merely silent.
///
/// A non-Hash argument DOES raise: that is a caller mistake, not a recording
/// failure, and it can only be reached by bypassing the facade.
unsafe extern "C" fn mark_correlation_api(self_val: VALUE, spec: VALUE) -> VALUE {
    let recorder = &mut *get_recorder(self_val);

    if !RB_TYPE_P(spec, rb_sys::ruby_value_type::RUBY_T_HASH) {
        raise_io_error("mark_correlation expects a Hash with symbol keys");
    }

    let was_in_hook = recorder.data.in_event_hook;
    recorder.data.in_event_hook = true;

    // The whole extraction runs under one `protect`, not just the individual
    // `to_s` dispatches: `rb_hash_aref` itself can execute Ruby (a Hash with a
    // `default_proc`), so "the conversions cannot escape" has to be a property
    // of the block rather than of each site in it.
    let data = &recorder.data;
    let marshalled = protect(|| MarkerSpec {
        direction: spec_string(data, spec, "direction"),
        boundary: spec_string(data, spec, "boundary"),
        key_value: spec_string(data, spec, "key_value"),
        show_value: spec_string(data, spec, "show_value"),
        description: spec_string(data, spec, "description"),
        key_text: spec_string(data, spec, "key_text"),
        show_text: spec_string(data, spec, "show_text"),
        marker_id: ruby_integer_to_u64(spec_value(spec, "marker_id")),
    });

    let outcome = match marshalled {
        Err(RubyRaised) => Err(RubyRaised),
        Ok(marker) => recorder.tracer.with(|tracer| match marker.marker_id {
            // The by-id path still carries the label, because the on-disk
            // payload spells `boundary_id` as text for the debugger while the
            // index keys on the id.
            Some(id) => TraceWriter::mark_correlation_by_id(
                tracer,
                id,
                &marker.boundary,
                &marker.direction,
                &marker.key_value,
                &marker.show_value,
                &marker.description,
                &marker.key_text,
                &marker.show_text,
            ),
            None => TraceWriter::mark_correlation(
                tracer,
                &marker.direction,
                &marker.boundary,
                &marker.key_value,
                &marker.show_value,
                &marker.description,
                &marker.key_text,
                &marker.show_text,
            ),
        }),
    };

    // Restored before anything can leave this function, on every path.
    recorder.data.in_event_hook = was_in_hook;

    match outcome {
        Ok(Ok(())) => Qtrue.into(),
        Ok(Err(e)) => {
            if debug_enabled() {
                eprintln!("codetracer-ruby-recorder: could not record correlation marker: {e}");
            }
            Qfalse.into()
        }
        Err(RubyRaised) => {
            if debug_enabled() {
                eprintln!(
                    "codetracer-ruby-recorder: correlation marker abandoned — a Ruby exception \
                     was raised while rendering its values"
                );
            }
            Qfalse.into()
        }
    }
}

/// Declare that this recording covers a distributed-trace span.
///
/// The ids arrive as lowercase-or-uppercase hex (32 characters for `trace_id`,
/// 16 for `span_id`) because that is what every OTel API hands a Ruby program.
/// The hex→bytes conversion is done by the SHARED library, not here: the
/// correlation index keys on the wire bytes, so a recorder that hashed the hex
/// rendering instead would build an index that is present, correct-looking, and
/// permanently unqueryable — the exact silent-failure class this whole contract
/// exists to remove.
///
/// Returns `true` on success and `false` when the writer refused the marker or
/// the ids were not valid hex; see [`mark_correlation_api`] for why it does not
/// raise.
unsafe extern "C" fn mark_span_coverage_api(
    self_val: VALUE,
    trace_id_hex: VALUE,
    span_id_hex: VALUE,
    wall_time_unix_ns: VALUE,
    monotonic_time_ns: VALUE,
) -> VALUE {
    let recorder = &mut *get_recorder(self_val);

    let was_in_hook = recorder.data.in_event_hook;
    recorder.data.in_event_hook = true;

    // Same rule as everywhere else on this path: every Ruby->Rust conversion
    // finishes before the tracer lock is taken.
    let trace_id = value_to_string_exception_safe(&recorder.data, trace_id_hex);
    let span_id = value_to_string_exception_safe(&recorder.data, span_id_hex);
    let wall = ruby_integer_to_u64(wall_time_unix_ns).unwrap_or(0);
    let monotonic = ruby_integer_to_u64(monotonic_time_ns).unwrap_or(0);

    let outcome = recorder.tracer.with(|tracer| {
        TraceWriter::mark_span_coverage_hex(tracer, &trace_id, &span_id, wall, monotonic)
    });

    recorder.data.in_event_hook = was_in_hook;

    match outcome {
        Ok(Ok(())) => Qtrue.into(),
        Ok(Err(e)) => {
            if debug_enabled() {
                eprintln!("codetracer-ruby-recorder: could not record span coverage: {e}");
            }
            Qfalse.into()
        }
        Err(RubyRaised) => Qfalse.into(),
    }
}

/// Decode the span stream of the `.ct` container at `path` into JSON.
///
/// The READ counterpart of [`register_span_api`], present so this recorder's own
/// integration tests assert on the spans they wrote through the CANONICAL Nim
/// decoder (`initSpanStreamReader`, the same one `ct print -f http` uses) rather
/// than through a second, test-only decoder that could agree with a writer bug.
///
/// A singleton method rather than an instance method: reading a container is not
/// an operation on a live recording, and a test process that only wants to
/// inspect a `.ct` file must not have to start one.
///
/// `settled` applies last-record-wins per `span_id` and sorts ascending by
/// `span_id` (what a panel displays); a false `settled` returns every record in
/// append order, open records included.
unsafe extern "C" fn span_stream_json(_klass: VALUE, path: VALUE, settled: VALUE) -> VALUE {
    let path_string = rstring_checked_or_empty(path);
    let want_settled = !NIL_P(settled) && settled != (Qfalse as VALUE);
    match read_span_stream_json(Path::new(&path_string), want_settled) {
        Ok(json) => rb_utf8_str_new(json.as_ptr() as *const c_char, json.len() as c_long),
        Err(e) => raise_io_error(&format!(
            "failed to read the span stream of {path_string}: {e}"
        )),
    }
}

/// The number of steps recorded in the `.ct` container at `path`.
///
/// Exposed alongside [`span_stream_json`] so a test can check that a span's
/// `[start_step, end_step]` really is a coordinate INSIDE that container — the
/// property that distinguishes an inline-bound span from the sidecar rows it
/// replaces.  Read through the canonical Nim reader.
unsafe extern "C" fn trace_step_count(_klass: VALUE, path: VALUE) -> VALUE {
    let path_string = rstring_checked_or_empty(path);
    match NimTraceReaderHandle::open(&path_string) {
        Ok(reader) => rb_ull2inum(reader.step_count()),
        Err(e) => raise_io_error(&format!("failed to open {path_string}: {e}")),
    }
}

unsafe fn ruby_method(func: *const ()) -> Option<RubyMethod> {
    Some(transmute::<*const (), RubyMethod>(func))
}

#[no_mangle]
pub extern "C" fn Init_codetracer_ruby_recorder() {
    unsafe {
        let class = rb_define_class(
            c"CodeTracerNativeRecorder".as_ptr() as *const c_char,
            rb_cObject,
        );
        rb_define_alloc_func(class, Some(ruby_recorder_alloc));

        rb_define_method(
            class,
            c"initialize".as_ptr() as *const c_char,
            ruby_method(initialize as *const ()),
            2,
        );
        rb_define_method(
            class,
            c"enable_tracing".as_ptr() as *const c_char,
            ruby_method(enable_tracing as *const ()),
            0,
        );
        rb_define_method(
            class,
            c"disable_tracing".as_ptr() as *const c_char,
            ruby_method(disable_tracing as *const ()),
            0,
        );
        rb_define_method(
            class,
            c"flush_trace".as_ptr() as *const c_char,
            ruby_method(flush_trace as *const ()),
            0,
        );
        rb_define_method(
            class,
            c"record_event".as_ptr() as *const c_char,
            ruby_method(record_event_api as *const ()),
            3,
        );
        // Request-span emission.  See the "Request / interval spans" section
        // above; `CodeTracer::Native` is the Ruby-side facade over these.
        rb_define_method(
            class,
            c"next_step_index".as_ptr() as *const c_char,
            ruby_method(next_step_index as *const ()),
            0,
        );
        rb_define_method(
            class,
            c"register_span".as_ptr() as *const c_char,
            ruby_method(register_span_api as *const ()),
            1,
        );
        rb_define_method(
            class,
            c"current_thread_id".as_ptr() as *const c_char,
            ruby_method(current_thread_id as *const ()),
            0,
        );
        // Correlation markers.  See the section above; `CodeTracer::Native`
        // is the process-wide facade over these, and it is what user code
        // spells (`mark_correlation_send` / `_recv`), because a traced program
        // never sees the recorder object.
        rb_define_method(
            class,
            c"ensure_marker_id".as_ptr() as *const c_char,
            ruby_method(ensure_marker_id_api as *const ()),
            1,
        );
        rb_define_method(
            class,
            c"mark_correlation".as_ptr() as *const c_char,
            ruby_method(mark_correlation_api as *const ()),
            1,
        );
        rb_define_method(
            class,
            c"mark_span_coverage".as_ptr() as *const c_char,
            ruby_method(mark_span_coverage_api as *const ()),
            4,
        );
        // Read side — singleton methods, because inspecting a finished
        // container is not an operation on a live recording.
        rb_define_singleton_method(
            class,
            c"span_stream_json".as_ptr() as *const c_char,
            ruby_method(span_stream_json as *const ()),
            2,
        );
        rb_define_singleton_method(
            class,
            c"trace_step_count".as_ptr() as *const c_char,
            ruby_method(trace_step_count as *const ()),
            1,
        );
    }
}
