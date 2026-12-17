//! In-process C ABI for the Windows desktop client. Only small commands/metadata
//! use JSON on capture. The image or original RTF/HTML travels as a byte slice.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use paste_core::*;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    ffi::{CStr, CString, c_char, c_void},
    panic::{AssertUnwindSafe, catch_unwind},
    path::Path,
    ptr,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
};

#[derive(Default)]
struct Updates(AtomicU64);
impl EngineEventListener for Updates {
    fn on_item_updated(&self, _: CardSummary, cause: ItemUpdateCause) {
        // Captures are returned directly to the caller. Only the background
        // metadata worker needs to invalidate already-visible results.
        if cause == ItemUpdateCause::LinkMetadata {
            self.0.fetch_add(1, Ordering::Release);
        }
    }
    fn on_history_changed(&self) {}
}

pub struct Bridge {
    engine: PasteEngine,
    updates: Arc<Updates>,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Command {
    Capture {
        generation: i64,
        source_app_id: String,
        source_app_name: String,
        text: Option<String>,
        rich_format: Option<RichFormat>,
        #[serde(default)]
        files: Vec<String>,
        #[serde(default)]
        concealed: bool,
        #[serde(default)]
        transient: bool,
    },
    State,
    Settings {
        patch: SettingsPatch,
    },
    Pause {
        until: Option<i64>,
    },
    Stats,
    Clear,
    Maintain,
    Query {
        filter: QueryFilter,
    },
    Sources,
    Detail {
        id: String,
        #[serde(default)]
        omit_rich: bool,
    },
    FirstFrame,
    Editable {
        id: String,
    },
    Edit {
        version: ContentVersion,
        text: String,
    },
    Rotate {
        version: ContentVersion,
        clockwise_quarters: u8,
    },
    Live {
        ids: Vec<String>,
    },
    Pasted {
        ids: Vec<String>,
    },
    Rename {
        id: String,
        title: Option<String>,
    },
    Boards,
    CreateBoard {
        name: String,
        color: PinboardColor,
        ids: Vec<String>,
    },
    UpdateBoard {
        id: String,
        name: Option<String>,
        color: Option<PinboardColor>,
    },
    DeleteBoard {
        id: String,
        confirmed: bool,
    },
    ReorderBoards {
        ids: Vec<String>,
    },
    Batch {
        ids: Vec<String>,
        change: CardBatchAction,
    },
    NextOcr,
    FinishOcr {
        job: ImageTextJob,
        text: Option<String>,
    },
    MetadataRevision,
    CheckUpdate {
        current_version: String,
        #[serde(default)]
        manifest_url: Option<String>,
    },
}

fn encode(value: impl Serialize) -> Result<String> {
    Ok(serde_json::to_string(&value)?)
}

fn detail(item: ItemDetail) -> serde_json::Value {
    match item {
        ItemDetail::Text { text, rich } => json!({
            "kind":"text", "text":text,
            "rich_format":rich.as_ref().map(|r| r.format),
            "rich":rich.map(|r| STANDARD.encode(r.data)),
        }),
        ItemDetail::Image {
            path,
            width,
            height,
            format,
        } => json!({"kind":"image", "path":path, "width":width, "height":height, "format":format}),
        ItemDetail::Files { files } => {
            // The stored metadata omits the local blob path. Only supply it
            // to the desktop client when loading the full detail.
            let files: Vec<_> = files
                .into_iter()
                .map(|file| {
                    json!({
                        "path":file.path, "exists":file.exists,
                        "image":file.image.map(|image| json!({
                            "blob_path":image.blob_path, "offset":image.offset,
                            "length":image.length, "format":image.format
                        }))
                    })
                })
                .collect();
            json!({"kind":"files", "files":files})
        }
        ItemDetail::Link {
            url,
            title,
            favicon_blob_hash,
            ..
        } => json!({
            "kind":"link", "text":url, "title":title, "favicon_blob_hash":favicon_blob_hash
        }),
        ItemDetail::Color { text, color } => json!({"kind":"color", "text":text, "color":color}),
    }
}

impl Bridge {
    fn open(dir: &str) -> Result<Self> {
        let updates = Arc::new(Updates::default());
        let engine = PasteEngine::open(dir, "windows", Some(updates.clone()))?;
        Ok(Self { engine, updates })
    }

    fn call(&self, request: &[u8], bytes: &[u8]) -> Result<String> {
        let engine = &self.engine;
        match serde_json::from_slice(request)? {
            Command::Capture {
                generation,
                source_app_id,
                source_app_name,
                text,
                rich_format,
                files,
                concealed,
                transient,
            } => {
                let mut image =
                    (rich_format.is_none() && !bytes.is_empty()).then(|| bytes.to_vec());
                // Win32 has one image for the whole clipboard, not per HDROP entry.
                let file_images = if files.len() == 1 && image.is_some() {
                    vec![image.take()]
                } else {
                    Vec::new()
                };
                let result = engine.ingest(RawClipboardSnapshot {
                    expected_clear_generation: Some(generation),
                    source_app_id,
                    source_app_name,
                    text,
                    files: files.into_iter().map(Some).collect(),
                    concealed,
                    transient,
                    rich: rich_format.map(|format| RichPayload {
                        format,
                        data: bytes.to_vec(),
                    }),
                    file_images,
                    image,
                    ..Default::default()
                })?;
                match result {
                    IngestResult::Inserted(card) => encode(json!({ "card":card, "inserted":true })),
                    IngestResult::Bumped(card) => encode(json!({ "card":card, "inserted":false })),
                    IngestResult::Ignored(reason) => encode(json!({ "ignored":reason })),
                }
            }
            Command::State => encode(engine.monitor_state()?),
            Command::Settings { patch } => encode(engine.update_settings(patch)?),
            Command::Pause { until } => {
                engine.set_capture_paused(until)?;
                encode(engine.monitor_state()?)
            }
            Command::Stats => encode(engine.get_storage_stats()?),
            Command::Clear => {
                engine.clear_history()?;
                encode(engine.monitor_state()?)
            }
            Command::Maintain => encode(engine.run_maintenance_gc()?),
            Command::Query { filter } => encode(engine.query_cards(filter)?),
            Command::Sources => encode(engine.list_source_apps()?),
            Command::Detail { id, omit_rich } => encode(detail(if omit_rich {
                engine.load_item_detail_without_rich(&id)?
            } else {
                engine.load_item_detail(&id)?
            })),
            Command::FirstFrame => encode(STANDARD.encode(first_frame_png(bytes)?)),
            Command::Editable { id } => {
                let draft = engine.load_editable(&id)?;
                encode(json!({"version":draft.version, "detail":detail(draft.detail)}))
            }
            Command::Edit { version, text } => {
                let rich = (!bytes.is_empty()).then(|| RichPayload {
                    format: RichFormat::Rtf,
                    data: bytes.to_vec(),
                });
                encode(engine.edit_item(&version, &text, rich.as_ref())?)
            }
            Command::Rotate {
                version,
                clockwise_quarters,
            } => encode(engine.rotate_image(&version, clockwise_quarters)?),
            Command::Live { ids } => encode(engine.live_item_ids(&ids)?),
            Command::Pasted { ids } => encode(engine.record_items_pasted(&ids)?),
            Command::Rename { id, title } => encode(engine.rename_item(&id, title)?),
            Command::Boards => encode(engine.list_pinboards()?),
            Command::CreateBoard { name, color, ids } => {
                encode(engine.create_pinboard_with_items(&name, color, &ids)?)
            }
            Command::UpdateBoard { id, name, color } => {
                encode(engine.update_pinboard(&id, name, color)?)
            }
            Command::DeleteBoard { id, confirmed } => {
                if confirmed {
                    engine.delete_pinboard(&id)?;
                    encode(true)
                } else {
                    encode(matches!(
                        engine.delete_pinboard_if_empty(&id)?,
                        DeletePinboardResult::Deleted
                    ))
                }
            }
            Command::ReorderBoards { ids } => encode(engine.reorder_pinboards(ids)?),
            Command::Batch { ids, change } => encode(engine.apply_card_batch(&ids, change)?),
            Command::NextOcr => encode(engine.next_image_text_job()?),
            Command::FinishOcr { job, text } => {
                encode(engine.finish_image_text(&job, text.as_deref())?)
            }
            Command::MetadataRevision => encode(self.updates.0.load(Ordering::Acquire)),
            Command::CheckUpdate {
                current_version,
                manifest_url,
            } => encode(paste_core::updater::check_for_update(
                &current_version,
                UpdatePlatform::WindowsX64,
                manifest_url.as_deref(),
                None,
            )?),
        }
    }
}

fn protect(f: impl FnOnce() -> Result<String>) -> *mut c_char {
    // No Rust unwind or borrowed memory may cross the ABI. JSON strings never
    // contain a literal NUL, including when clipboard text does.
    let value = match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(value)) => value,
        Ok(Err(err)) => json!({ "error":err.to_string() }).to_string(),
        Err(_) => json!({ "error":"Plio engine failed" }).to_string(),
    };
    CString::new(value).map_or(ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// The caller provides a valid NUL-terminated UTF-8 directory and writable handle
/// slot. Release the returned string with paste_free and a non-null handle with paste_close.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn paste_open(
    directory: *const c_char,
    handle: *mut *mut Bridge,
) -> *mut c_char {
    protect(|| {
        unsafe { *handle = ptr::null_mut() };
        let dir = unsafe { CStr::from_ptr(directory) }
            .to_str()
            .map_err(|_| PasteError::InvalidInput("invalid directory".into()))?;
        let bridge = Box::new(Bridge::open(dir)?);
        unsafe { *handle = Box::into_raw(bridge) };
        encode(())
    })
}

/// # Safety
/// The SafeHandle must keep the bridge alive for this call. Request is a valid
/// NUL-terminated string. Data is readable for len bytes or null when len is zero.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn paste_call(
    handle: *const Bridge,
    request: *const c_char,
    data: *const u8,
    len: usize,
) -> *mut c_char {
    protect(|| {
        let bytes = if len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(data, len) }
        };
        let request = unsafe { CStr::from_ptr(request) }.to_bytes();
        unsafe { &*handle }.call(request, bytes)
    })
}

#[derive(Deserialize)]
struct DownloadUpdateRequest {
    release: UpdateRelease,
    destination: String,
}

pub type UpdateProgressCallback =
    extern "C" fn(downloaded: u64, total: u64, user_data: *mut c_void) -> bool;

/// # Safety
/// Request is a valid NUL-terminated UTF-8 JSON object containing `release` and `destination`.
/// `on_progress`, when non-null, must remain valid for the duration of the call.
/// Release the returned string with `paste_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn paste_download_update(
    request: *const c_char,
    on_progress: Option<UpdateProgressCallback>,
    user_data: *mut c_void,
) -> *mut c_char {
    protect(|| {
        let raw = unsafe { CStr::from_ptr(request) }.to_bytes();
        let req: DownloadUpdateRequest = serde_json::from_slice(raw)?;
        let cancel = AtomicBool::new(false);
        let saved = paste_core::updater::download_update(
            &req.release,
            Path::new(&req.destination),
            &cancel,
            |downloaded, total| {
                if let Some(cb) = on_progress
                    && !cb(downloaded, total, user_data)
                {
                    cancel.store(true, Ordering::Release);
                }
            },
        )?;
        encode(saved.to_string_lossy().into_owned())
    })
}

/// # Safety
/// Accepts a non-null string returned by paste_call or paste_open exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn paste_free(value: *mut c_char) {
    drop(unsafe { CString::from_raw(value) });
}

/// # Safety
/// Called exactly once per successful open, after all calls have returned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn paste_close(handle: *mut Bridge) {
    let _ = catch_unwind(AssertUnwindSafe(|| drop(unsafe { Box::from_raw(handle) })));
}

#[cfg(test)]
mod tests;
