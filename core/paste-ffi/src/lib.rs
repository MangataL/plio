mod schema;
use core::{
    CardBatchAction, CardPage, CardSummary, ContentVersion, DeletePinboardResult, EditableContent,
    ImageTextJob, IngestResult, ItemDetail, ItemUpdateCause, MonitorState, PasteMode, Pinboard,
    PinboardColor, PlainTextModifier, QueryFilter, QuickPasteModifier, RawClipboardSnapshot,
    Result, RetentionPolicy, RichPayload, Settings, SourceAppSummary, StorageStats,
    UpdateCheckResult, UpdatePlatform, UpdateRelease,
};
use paste_core as core;
use std::{
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};

uniffi::setup_scaffolding!();

#[uniffi::export(callback_interface)]
pub trait EngineEventListener: Send + Sync {
    fn on_item_updated(&self, card: CardSummary, cause: ItemUpdateCause);
    fn on_history_changed(&self);
}
struct Listener(Box<dyn EngineEventListener>);
impl core::EngineEventListener for Listener {
    fn on_item_updated(&self, card: CardSummary, cause: ItemUpdateCause) {
        self.0.on_item_updated(card, cause);
    }
    fn on_history_changed(&self) {
        self.0.on_history_changed();
    }
}

#[derive(uniffi::Enum)]
pub enum ShortcutChange {
    PlatformDefault,
    Custom { value: String },
}
impl ShortcutChange {
    fn into_override(self) -> Option<String> {
        if let Self::Custom { value } = self {
            Some(value)
        } else {
            None
        }
    }
}
#[derive(uniffi::Enum)]
pub enum SkippedUpdateChange {
    Clear,
    Version { value: String },
}
impl SkippedUpdateChange {
    fn into_override(self) -> Option<String> {
        if let Self::Version { value } = self {
            Some(value)
        } else {
            None
        }
    }
}

#[uniffi::export(callback_interface)]
pub trait UpdateDownloadObserver: Send + Sync {
    fn on_progress(&self, downloaded_bytes: u64, total_bytes: u64);
}

#[derive(uniffi::Object)]
pub struct UpdateCancellation(Arc<AtomicBool>);

#[uniffi::export]
impl UpdateCancellation {
    #[uniffi::constructor]
    #[allow(clippy::new_without_default)]
    pub fn new() -> Arc<Self> {
        Arc::new(Self(Arc::new(AtomicBool::new(false))))
    }
    pub fn cancel(&self) {
        self.0.store(true, Ordering::Release);
    }
}

#[uniffi::export]
pub fn default_update_manifest_url() -> String {
    core::updater::default_manifest_url()
}

#[uniffi::export]
pub fn check_for_update(
    current_version: String,
    platform: UpdatePlatform,
    manifest_url: Option<String>,
) -> Result<UpdateCheckResult> {
    core::updater::check_for_update(&current_version, platform, manifest_url.as_deref(), None)
}

#[uniffi::export]
pub fn download_update(
    release: UpdateRelease,
    destination_path: String,
    cancellation: Arc<UpdateCancellation>,
    observer: Option<Box<dyn UpdateDownloadObserver>>,
) -> Result<String> {
    let path = core::updater::download_update(
        &release,
        Path::new(&destination_path),
        &cancellation.0,
        |downloaded, total| {
            if let Some(obs) = &observer {
                obs.on_progress(downloaded, total);
            }
        },
    )?;
    Ok(path.to_string_lossy().into_owned())
}

#[derive(Default, uniffi::Record)]
pub struct SettingsPatch {
    #[uniffi(default = None)]
    pub retention_policy: Option<RetentionPolicy>,
    #[uniffi(default = None)]
    pub max_item_bytes: Option<u64>,
    #[uniffi(default = None)]
    pub ignored_apps: Option<Vec<String>>,
    #[uniffi(default = None)]
    pub link_previews: Option<bool>,
    #[uniffi(default = None)]
    pub image_text_search: Option<bool>,
    #[uniffi(default = None)]
    pub sound_enabled: Option<bool>,
    #[uniffi(default = None)]
    pub launch_at_login: Option<bool>,
    #[uniffi(default = None)]
    pub shortcut: Option<ShortcutChange>,
    #[uniffi(default = None)]
    pub stack_shortcut: Option<ShortcutChange>,
    #[uniffi(default = None)]
    pub paste_mode: Option<PasteMode>,
    #[uniffi(default = None)]
    pub always_paste_plain_text: Option<bool>,
    #[uniffi(default = None)]
    pub keep_panel_open_after_adding_to_stack: Option<bool>,
    #[uniffi(default = None)]
    pub quick_paste_modifier: Option<QuickPasteModifier>,
    #[uniffi(default = None)]
    pub plain_text_key: Option<PlainTextModifier>,
    #[uniffi(default = None)]
    pub ignore_concealed: Option<bool>,
    #[uniffi(default = None)]
    pub ignore_transient: Option<bool>,
    #[uniffi(default = None)]
    pub show_during_screen_sharing: Option<bool>,
    #[uniffi(default = None)]
    pub ignored_apps_initialized: Option<bool>,
    #[uniffi(default = None)]
    pub auto_check_updates: Option<bool>,
    #[uniffi(default = None)]
    pub skipped_update_version: Option<SkippedUpdateChange>,
}

#[uniffi::export]
pub fn first_frame_png(bytes: Vec<u8>) -> Result<Vec<u8>> {
    core::first_frame_png(&bytes)
}

#[derive(uniffi::Object)]
pub struct PasteEngine(core::PasteEngine);

#[uniffi::export]
impl PasteEngine {
    #[uniffi::constructor]
    pub fn open(
        data_dir: String,
        device_id: String,
        event_listener: Option<Box<dyn EngineEventListener>>,
    ) -> Result<Arc<Self>> {
        let listener =
            event_listener.map(|l| Arc::new(Listener(l)) as Arc<dyn core::EngineEventListener>);
        Ok(Arc::new(Self(core::PasteEngine::open(
            data_dir, device_id, listener,
        )?)))
    }
    pub fn ingest(&self, snapshot: RawClipboardSnapshot) -> Result<IngestResult> {
        self.0.ingest(snapshot)
    }
    pub fn next_image_text_job(&self) -> Result<Option<ImageTextJob>> {
        self.0.next_image_text_job()
    }
    pub fn finish_image_text(&self, job: ImageTextJob, text: Option<String>) -> Result<bool> {
        self.0.finish_image_text(&job, text.as_deref())
    }
    pub fn query_cards(&self, filter: QueryFilter) -> Result<CardPage> {
        self.0.query_cards(filter)
    }
    pub fn live_item_ids(&self, ids: Vec<String>) -> Result<Vec<String>> {
        self.0.live_item_ids(&ids)
    }
    pub fn list_pinboards(&self) -> Result<Vec<Pinboard>> {
        self.0.list_pinboards()
    }
    pub fn create_pinboard(&self, name: String, color: PinboardColor) -> Result<Pinboard> {
        self.0.create_pinboard(&name, color)
    }
    pub fn create_pinboard_with_item(
        &self,
        name: String,
        color: PinboardColor,
        item_id: String,
    ) -> Result<Pinboard> {
        self.0
            .create_pinboard_with_item(&name, color, Some(&item_id))
    }
    pub fn create_pinboard_with_items(
        &self,
        name: String,
        color: PinboardColor,
        item_ids: Vec<String>,
    ) -> Result<Pinboard> {
        self.0.create_pinboard_with_items(&name, color, &item_ids)
    }
    pub fn apply_card_batch(&self, item_ids: Vec<String>, action: CardBatchAction) -> Result<bool> {
        self.0.apply_card_batch(&item_ids, action)
    }
    pub fn record_items_pasted(&self, ids: Vec<String>) -> Result<()> {
        self.0.record_items_pasted(&ids)
    }
    pub fn update_pinboard(
        &self,
        id: String,
        name: Option<String>,
        color: Option<PinboardColor>,
    ) -> Result<Pinboard> {
        self.0.update_pinboard(&id, name, color)
    }
    pub fn delete_pinboard_if_empty(&self, id: String) -> Result<DeletePinboardResult> {
        self.0.delete_pinboard_if_empty(&id)
    }
    pub fn delete_pinboard(&self, id: String) -> Result<()> {
        self.0.delete_pinboard(&id)
    }
    pub fn reorder_pinboards(&self, ids: Vec<String>) -> Result<()> {
        self.0.reorder_pinboards(ids)
    }
    pub fn pin_item(&self, pinboard_id: String, item_id: String) -> Result<bool> {
        self.0.pin_item(&pinboard_id, &item_id)
    }
    pub fn unpin_item(&self, pinboard_id: String, item_id: String) -> Result<()> {
        self.0.unpin_item(&pinboard_id, &item_id)
    }
    pub fn remove_item_reference(
        &self,
        item_id: String,
        pinboard_id: Option<String>,
        require_retained: bool,
    ) -> Result<()> {
        self.0
            .remove_item_reference(&item_id, pinboard_id.as_deref(), require_retained)
    }
    pub fn move_pinboard_item(
        &self,
        pinboard_id: String,
        item_id: String,
        to_index: u32,
    ) -> Result<()> {
        self.0.move_pinboard_item(&pinboard_id, &item_id, to_index)
    }
    pub fn rename_item(&self, id: String, title: Option<String>) -> Result<CardSummary> {
        self.0.rename_item(&id, title)
    }
    pub fn delete_item_permanently(&self, id: String) -> Result<()> {
        self.0.delete_item_permanently(&id)
    }
    pub fn list_source_apps(&self) -> Result<Vec<SourceAppSummary>> {
        self.0.list_source_apps()
    }
    pub fn get_storage_stats(&self) -> Result<StorageStats> {
        self.0.get_storage_stats()
    }
    pub fn record_item_pasted(&self, id: String) -> Result<()> {
        self.0.record_item_pasted(&id)
    }
    pub fn load_editable(&self, id: String) -> Result<EditableContent> {
        self.0.load_editable(&id)
    }
    pub fn rotate_image(
        &self,
        version: ContentVersion,
        clockwise_quarters: u8,
    ) -> Result<CardSummary> {
        self.0.rotate_image(&version, clockwise_quarters)
    }
    pub fn edit_item(
        &self,
        version: ContentVersion,
        text: String,
        rich: Option<RichPayload>,
    ) -> Result<CardSummary> {
        self.0.edit_item(&version, &text, rich.as_ref())
    }
    pub fn load_item_detail(&self, id: String) -> Result<ItemDetail> {
        self.0.load_item_detail(&id)
    }
    pub fn delete_item(&self, id: String) -> Result<()> {
        self.0.delete_item(&id)
    }
    pub fn clear_history(&self) -> Result<()> {
        self.0.clear_history()
    }
    pub fn run_maintenance_gc(&self) -> Result<()> {
        self.0.run_maintenance_gc()
    }
    pub fn get_settings(&self) -> Result<Settings> {
        self.0.get_settings()
    }
    pub fn monitor_state(&self) -> Result<MonitorState> {
        self.0.monitor_state()
    }
    pub fn update_settings(&self, patch: SettingsPatch) -> Result<Settings> {
        self.0.update_settings(core::SettingsPatch {
            retention_policy: patch.retention_policy,
            max_item_bytes: patch.max_item_bytes,
            ignored_apps: patch.ignored_apps,
            link_previews: patch.link_previews,
            image_text_search: patch.image_text_search,
            sound_enabled: patch.sound_enabled,
            launch_at_login: patch.launch_at_login,
            shortcut: patch.shortcut.map(ShortcutChange::into_override),
            stack_shortcut: patch.stack_shortcut.map(ShortcutChange::into_override),
            paste_mode: patch.paste_mode,
            always_paste_plain_text: patch.always_paste_plain_text,
            keep_panel_open_after_adding_to_stack: patch.keep_panel_open_after_adding_to_stack,
            quick_paste_modifier: patch.quick_paste_modifier,
            plain_text_key: patch.plain_text_key,
            ignore_concealed: patch.ignore_concealed,
            ignore_transient: patch.ignore_transient,
            show_during_screen_sharing: patch.show_during_screen_sharing,
            ignored_apps_initialized: patch.ignored_apps_initialized,
            auto_check_updates: patch.auto_check_updates,
            skipped_update_version: patch
                .skipped_update_version
                .map(SkippedUpdateChange::into_override),
        })
    }
    pub fn set_capture_paused(&self, until_epoch_ms: Option<i64>) -> Result<()> {
        self.0.set_capture_paused(until_epoch_ms)
    }
    pub fn is_capture_paused(&self) -> Result<bool> {
        self.0.is_capture_paused()
    }
    pub fn update_link_metadata(
        &self,
        id: String,
        title: Option<String>,
        favicon_blob_hash: Option<String>,
    ) -> Result<()> {
        self.0.update_link_metadata(&id, title, favicon_blob_hash)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn image_text_bridge_publishes_only_the_first_completion() {
        let dir = tempfile::tempdir().unwrap();
        let engine =
            PasteEngine::open(dir.path().display().to_string(), "mac".into(), None).unwrap();
        engine
            .update_settings(SettingsPatch {
                image_text_search: Some(true),
                ..Default::default()
            })
            .unwrap();
        let before = engine.monitor_state().unwrap();
        assert!(before.settings.image_text_search);
        // A single black pixel with a two-entry GIF palette.
        let pixel =
            b"GIF89a\x01\0\x01\0\x80\0\0\0\0\0\xff\xff\xff,\0\0\0\0\x01\0\x01\0\0\x02\x02D\x01\0;";
        engine
            .ingest(RawClipboardSnapshot {
                image: Some(pixel.to_vec()),
                ..Default::default()
            })
            .unwrap();
        let job = engine.next_image_text_job().unwrap().unwrap();
        assert!(
            engine
                .finish_image_text(job.clone(), Some("receipt".into()))
                .unwrap()
        );
        assert!(!engine.finish_image_text(job, Some("late".into())).unwrap());
        assert_eq!(
            engine.monitor_state().unwrap().image_text_revision,
            before.image_text_revision + 1
        );
        assert!(engine.next_image_text_job().unwrap().is_none());
    }

    #[test]
    fn stack_live_ids_cross_the_bridge_and_retire_on_clear() {
        let dir = tempfile::tempdir().unwrap();
        let engine =
            PasteEngine::open(dir.path().display().to_string(), "mac".into(), None).unwrap();
        let version = engine.monitor_state().unwrap().clear_generation;
        let snapshot = RawClipboardSnapshot {
            text: Some("stack".into()),
            expected_clear_generation: Some(version),
            ..Default::default()
        };
        let IngestResult::Inserted(card) = engine.ingest(snapshot.clone()).unwrap() else {
            panic!("expected a new card");
        };
        let ids = vec![card.id.clone(), "missing".into()];
        assert_eq!(engine.live_item_ids(ids.clone()).unwrap(), [card.id]);
        engine.clear_history().unwrap();
        assert!(engine.live_item_ids(ids).unwrap().is_empty());
        assert!(matches!(
            engine.ingest(snapshot).unwrap(),
            IngestResult::Ignored(_)
        ));
    }

    #[test]
    fn stack_shortcut_is_independent_and_resettable() {
        let dir = tempfile::tempdir().unwrap();
        let open =
            || PasteEngine::open(dir.path().display().to_string(), "mac".into(), None).unwrap();
        let engine = open();
        assert_eq!(engine.get_settings().unwrap().stack_shortcut, None);
        engine
            .update_settings(SettingsPatch {
                stack_shortcut: Some(ShortcutChange::Custom {
                    value: "ctrl+cmd+k".into(),
                }),
                ..Default::default()
            })
            .unwrap();
        engine
            .update_settings(SettingsPatch {
                shortcut: Some(ShortcutChange::Custom {
                    value: "cmd+j".into(),
                }),
                ..Default::default()
            })
            .unwrap();
        drop(engine);
        let engine = open();
        assert_eq!(
            engine.get_settings().unwrap().stack_shortcut.as_deref(),
            Some("ctrl+cmd+k")
        );
        let saved = engine
            .update_settings(SettingsPatch {
                stack_shortcut: Some(ShortcutChange::PlatformDefault),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(saved.shortcut.as_deref(), Some("cmd+j"));
        assert_eq!(open().get_settings().unwrap().stack_shortcut, None);
    }

    #[test]
    fn partial_settings_updates_survive_reopening() {
        let dir = tempfile::tempdir().unwrap();
        let open =
            || PasteEngine::open(dir.path().display().to_string(), "mac".into(), None).unwrap();
        let engine = open();
        let settings = engine
            .update_settings(SettingsPatch {
                shortcut: Some(ShortcutChange::Custom {
                    value: "cmd+k".into(),
                }),
                always_paste_plain_text: Some(true),
                keep_panel_open_after_adding_to_stack: Some(true),
                ..Default::default()
            })
            .unwrap();
        assert_eq!(settings.shortcut.as_deref(), Some("cmd+k"));
        assert!(settings.always_paste_plain_text);
        engine
            .update_settings(SettingsPatch {
                shortcut: Some(ShortcutChange::PlatformDefault),
                ..Default::default()
            })
            .unwrap();
        drop(engine);
        let saved = open().get_settings().unwrap();
        assert!(saved.shortcut.is_none());
        assert!(saved.always_paste_plain_text);
        assert!(saved.keep_panel_open_after_adding_to_stack);
    }

    #[test]
    fn edit_bridge_roundtrips_a_format_only_change() {
        let dir = tempfile::tempdir().unwrap();
        let engine =
            PasteEngine::open(dir.path().display().to_string(), "mac".into(), None).unwrap();
        let IngestResult::Inserted(card) = engine
            .ingest(RawClipboardSnapshot {
                text: Some("draft".into()),
                ..Default::default()
            })
            .unwrap()
        else {
            panic!()
        };
        let draft = engine.load_editable(card.id.clone()).unwrap();
        assert_eq!(
            draft.detail,
            ItemDetail::Text {
                text: "draft".into(),
                rich: None
            }
        );
        let rich = core::RichPayload {
            format: core::RichFormat::Rtf,
            data: br"{\rtf1\b draft}".to_vec(),
        };
        let edited = engine
            .edit_item(draft.version, "draft".into(), Some(rich.clone()))
            .unwrap();
        assert_eq!(edited.id, card.id);
        assert_eq!(
            engine.load_item_detail(edited.id).unwrap(),
            ItemDetail::Text {
                text: "draft".into(),
                rich: Some(rich)
            }
        );
    }
}
