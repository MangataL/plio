//! Local, platform-independent clipboard history. All timestamps are Unix milliseconds.
mod blob;
mod capture;
mod detail;
mod edit;
mod image_text;
mod link;
mod model;
mod pinboard;
mod query;
mod storage;
pub mod updater;

pub use image_text::ImageTextJob;
pub use model::*;
pub use updater::{UpdateCheckResult, UpdatePlatform, UpdateRelease};

use blob::Blobs;
use rusqlite::{Connection, params};
use std::{
    path::{Path, PathBuf},
    sync::{Arc, Mutex, MutexGuard},
    time::{SystemTime, UNIX_EPOCH},
};

type CaptureOutcome = (IngestResult, Option<link::CaptureEpoch>);

/// Flatten an animation for clients whose native decoder selects a different frame.
pub fn first_frame_png(bytes: &[u8]) -> Result<Vec<u8>> {
    Ok(capture::Raster::decode(bytes)?.png()?)
}

pub struct PasteEngine {
    worker: link::LinkMetadataWorker,
    data_dir: PathBuf,
    db: Arc<Mutex<Connection>>,
    // A long phrase search must not occupy the capture, policy or OCR writer lock.
    reader: Mutex<Connection>,
    blobs: Blobs,
    device_id: String,
    listener: Option<Arc<dyn EngineEventListener>>,
}

impl PasteEngine {
    pub fn open(
        data_dir: impl AsRef<Path>,
        device_id: impl Into<String>,
        event_listener: Option<Arc<dyn EngineEventListener>>,
    ) -> Result<Self> {
        Self::open_with_network(
            data_dir.as_ref(),
            device_id.into(),
            event_listener,
            link::PublicNetwork::default(),
        )
    }
    fn open_with_network(
        dir: &Path,
        device_id: String,
        event_listener: Option<Arc<dyn EngineEventListener>>,
        network: impl link::Network,
    ) -> Result<Self> {
        let blobs = Blobs::open(dir)?;
        let db = Arc::new(Mutex::new(storage::open(dir)?));
        let reader = Mutex::new(storage::open_reader(dir)?);
        let worker = link::LinkMetadataWorker::start(
            dir,
            db.clone(),
            blobs.clone(),
            event_listener.clone(),
            network,
        )?;
        Ok(Self {
            worker,
            data_dir: dir.to_path_buf(),
            db,
            reader,
            blobs,
            device_id,
            listener: event_listener,
        })
    }
    fn db(&self) -> Result<MutexGuard<'_, Connection>> {
        self.db
            .lock()
            .map_err(|_| PasteError::Storage("database lock poisoned".into()))
    }
    pub fn ingest(&self, snapshot: RawClipboardSnapshot) -> Result<IngestResult> {
        let (result, epoch) = self.capture_snapshot(&snapshot)?;
        if let (Some(l), IngestResult::Inserted(card) | IngestResult::Bumped(card)) =
            (&self.listener, &result)
        {
            l.on_item_updated(card.clone(), ItemUpdateCause::Capture);
        }
        if let Some(epoch) = epoch {
            self.worker.submit(&result, epoch);
        }
        Ok(result)
    }
    fn capture_snapshot(&self, snapshot: &RawClipboardSnapshot) -> Result<CaptureOutcome> {
        let policy = self.capture_policy(snapshot)?;
        let expected = snapshot
            .expected_clear_generation
            .unwrap_or(policy.clear_generation);
        if let Some(reason) = policy.rejection_since(expected) {
            return Ok((IngestResult::Ignored(reason), None));
        }
        let Some(content) = capture::Content::select(snapshot) else {
            return Ok((IngestResult::Ignored(IgnoreReason::Empty), None));
        };
        let hash = content.fingerprint();
        if matches!(content, capture::Content::Image(_))
            && let Some(saved) = self.reuse_thumbnail(snapshot, policy.clear_generation, &hash)?
        {
            return Ok(saved);
        }
        let (hash, item) = match content.prepare_with_fallback(snapshot, hash) {
            Ok(prepared) => prepared,
            Err(reason) => return Ok((IngestResult::Ignored(reason), None)),
        };
        self.save_prepared(snapshot, policy.clear_generation, &hash, &item)
    }

    fn save_prepared(
        &self,
        snapshot: &RawClipboardSnapshot,
        generation: i64,
        hash: &blake3::Hash,
        item: &capture::Prepared<'_>,
    ) -> Result<CaptureOutcome> {
        // Skip the filesystem entirely for inline captures. A clear during decode
        // must not even recreate unreferenced files after the sweep has finished.
        let access = item.has_blobs().then(|| self.blobs.access()).transpose()?;
        let hashes = if let Some(access) = &access {
            let current = self.capture_policy(snapshot)?;
            if let Some(reason) = current.rejection_since(generation) {
                return Ok((IngestResult::Ignored(reason), None));
            }
            storage::BlobHashes::publish(access, item)?
        } else {
            storage::BlobHashes::default()
        };
        Ok(self
            .write_capture(
                snapshot,
                generation,
                hash,
                storage::CaptureData::Prepared(item, hashes),
            )?
            .expect("prepared capture is complete"))
    }

    fn reuse_thumbnail(
        &self,
        snapshot: &RawClipboardSnapshot,
        generation: i64,
        fingerprint: &blake3::Hash,
    ) -> Result<Option<CaptureOutcome>> {
        let hash = { storage::thumbnail_hash(&*self.db()?, fingerprint)? };
        let Some(hash) = hash else { return Ok(None) };
        if !self.blobs.path(&hash)?.try_exists()? {
            return Ok(None);
        }
        self.write_capture(
            snapshot,
            generation,
            fingerprint,
            storage::CaptureData::ExistingThumbnail(hash),
        )
    }

    fn capture_policy(&self, snapshot: &RawClipboardSnapshot) -> Result<storage::CapturePolicy> {
        storage::capture_policy(&*self.db()?, snapshot, now()?)
    }

    fn write_capture(
        &self,
        snapshot: &RawClipboardSnapshot,
        clear_generation: i64,
        hash: &blake3::Hash,
        item: storage::CaptureData<'_>,
    ) -> Result<Option<CaptureOutcome>> {
        let mut db = self.db()?;
        let tx = db.transaction()?;
        let now = now()?;
        let policy = storage::capture_policy(&tx, snapshot, now)?;
        if let Some(reason) = policy.rejection_since(clear_generation) {
            return Ok(Some((IngestResult::Ignored(reason), None)));
        }
        let result = storage::save(&tx, &self.blobs, &self.device_id, snapshot, hash, item, now)?;
        let epoch = policy
            .link_previews
            .then(|| self.worker.epoch(policy.clear_generation));
        tx.commit()?;
        Ok(result.map(|result| (result, epoch)))
    }

    pub fn query_cards(&self, filter: QueryFilter) -> Result<CardPage> {
        let mut reader = self
            .reader
            .lock()
            .map_err(|_| PasteError::Storage("query lock poisoned".into()))?;
        // Keep page rows and their memberships in the same committed snapshot.
        let tx = reader.transaction_with_behavior(rusqlite::TransactionBehavior::Deferred)?;
        let page = query::page(&tx, &self.blobs, filter)?;
        tx.commit()?;
        Ok(page)
    }
    pub fn list_source_apps(&self) -> Result<Vec<SourceAppSummary>> {
        query::apps(&*self.db()?)
    }
    /// A pin may keep an item alive after it has left history.
    pub fn live_item_ids(&self, ids: &[String]) -> Result<Vec<String>> {
        let json = serde_json::to_string(ids)?;
        let db = self.db()?;
        let mut stmt = db.prepare_cached(
            "SELECT id FROM items WHERE deleted_at IS NULL AND id IN (SELECT value FROM json_each(?))",
        )?;
        Ok(stmt
            .query_map([json], |row| row.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    }
    pub fn get_storage_stats(&self) -> Result<StorageStats> {
        let item_count = {
            let db = self.db()?;
            storage::item_count(&db)?
        };
        let total_bytes =
            storage::database_bytes(&self.data_dir)?.saturating_add(self.blobs.total_bytes()?);
        Ok(StorageStats {
            item_count,
            total_bytes,
        })
    }

    /// Moves a pasted item to the front and refreshes its retention timestamp.
    pub fn record_item_pasted(&self, id: &str) -> Result<()> {
        self.record_items_pasted(&[id.to_owned()])
    }

    pub fn record_items_pasted(&self, ids: &[String]) -> Result<()> {
        let changed = {
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let now = now()?;
            let mut changed = 0;
            let mut update = tx.prepare_cached(
                "UPDATE items SET updated_at=? WHERE id=? AND deleted_at IS NULL",
            )?;
            for id in ids.iter().rev() {
                let stamp = storage::newest_time(&tx, id, now)?;
                changed += update.execute(params![stamp, id])?;
            }
            drop(update);
            tx.commit()?;
            changed
        };
        if changed > 0 {
            self.notify_history();
        }
        Ok(())
    }

    /// Returned paths are owned by the history and may be removed after deletion and GC.
    pub fn load_item_detail(&self, id: &str) -> Result<ItemDetail> {
        self.load_detail_with_probe(id, true, Path::try_exists)
    }

    /// Skip opening the optional RTF/HTML blob when only unformatted text
    /// is needed. Other item kinds retain their usual detail and file checks.
    pub fn load_item_detail_without_rich(&self, id: &str) -> Result<ItemDetail> {
        self.load_detail_with_probe(id, false, Path::try_exists)
    }

    fn load_detail_with_probe(
        &self,
        id: &str,
        include_rich: bool,
        probe: impl Fn(&Path) -> std::io::Result<bool>,
    ) -> Result<ItemDetail> {
        if let Some(text) = detail::inline_text(&*self.db()?, id, include_rich)? {
            return Ok(ItemDetail::Text { text, rich: None });
        }
        let snapshot = {
            let _access = self.blobs.access()?;
            let mut stored = detail::load(&*self.db()?, id)?;
            if !include_rich {
                stored.omit_rich();
            }
            stored.decode(&self.blobs)?
        };
        snapshot.resolve(probe)
    }
    pub fn delete_item(&self, id: &str) -> Result<()> {
        self.remove_item_reference(id, None, false)
    }
    pub fn clear_history(&self) -> Result<()> {
        self.collect_history(true, || storage::compact(&*self.db()?))
    }
    pub fn run_maintenance_gc(&self) -> Result<()> {
        self.collect_history(false, || Ok(()))
    }
    fn collect_history(&self, clear: bool, finish: impl FnOnce() -> Result<()>) -> Result<()> {
        let mut notify = false;
        let result = {
            let mut db = self.db()?;
            storage::with_durable_deletes(&mut db, |db| {
                let tx = db.transaction()?;
                let changes = if clear {
                    self.worker.invalidate();
                    storage::clear(&tx)?
                } else {
                    storage::expire(&tx, now()?)?
                };
                tx.commit()?;
                notify = clear || changes > 0;
                Ok(())
            })
        }
        // Release disk space before VACUUM needs room for a second copy. A
        // failed compaction must not strand all the blobs we just unreferenced.
        .and_then(|()| self.blobs.sweep(|| storage::live_blob_hashes(&*self.db()?)))
        .and_then(|()| finish());
        if notify {
            self.notify_history();
        }
        result
    }
    fn notify_history(&self) {
        if let Some(l) = &self.listener {
            l.on_history_changed();
        }
    }
    pub fn get_settings(&self) -> Result<Settings> {
        storage::settings(&*self.db()?)
    }
    pub fn monitor_state(&self) -> Result<MonitorState> {
        storage::monitor_state(&*self.db()?, now()?)
    }
    pub fn update_settings(&self, mut patch: SettingsPatch) -> Result<Settings> {
        patch.retention_policy = patch
            .retention_policy
            .map(RetentionPolicy::for_storage)
            .transpose()?;
        let mut db = self.db()?;
        let tx = db.transaction()?;
        let disable = patch.link_previews == Some(false);
        let settings = storage::save_settings(&tx, patch)?;
        if disable {
            // Revoke while SQLite still serializes this update against re-enabling and ingest.
            self.worker.invalidate();
        }
        tx.commit()?;
        Ok(settings)
    }

    /// None resumes capture. Some(i64::MAX) pauses until manually resumed.
    pub fn set_capture_paused(&self, until_epoch_ms: Option<i64>) -> Result<()> {
        self.db()?.execute(
            "UPDATE config SET paused_until=? WHERE id=1",
            [until_epoch_ms],
        )?;
        Ok(())
    }
    pub fn is_capture_paused(&self) -> Result<bool> {
        storage::paused(&*self.db()?, now()?)
    }

    fn link_body(
        &self,
        id: &str,
        access: &blob::BlobAccess<'_>,
        favicon_blob_hash: Option<&str>,
    ) -> Result<(ContentVersion, String)> {
        let stored = detail::load(&*self.db()?, id)?;
        let detail::Snapshot::Ready(ItemDetail::Link { url, .. }) = stored.decode(&self.blobs)?
        else {
            return Err(PasteError::InvalidInput("expected a link".into()));
        };
        let body = capture::indexed_body(&url);
        if let Some(hash) = favicon_blob_hash {
            access.require_file(hash)?;
        }
        Ok((stored.version, body))
    }

    /// Replaces fetched link metadata without changing chronological position.
    pub fn update_link_metadata(
        &self,
        id: &str,
        title: Option<String>,
        favicon_blob_hash: Option<String>,
    ) -> Result<()> {
        let card = {
            let access = self.blobs.access()?;
            let (version, body) = self.link_body(id, &access, favicon_blob_hash.as_deref())?;
            let mut db = self.db()?;
            let tx = db.transaction()?;
            let update = storage::LinkUpdate {
                title,
                favicon: favicon_blob_hash,
                ..Default::default()
            };
            let card = storage::update_link(&tx, &self.blobs, &version, body, update)?;
            tx.commit()?;
            card
        };
        if let Some(l) = &self.listener {
            l.on_item_updated(card, ItemUpdateCause::LinkMetadata);
        }
        Ok(())
    }
}
fn now() -> Result<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .map_err(|e| PasteError::Storage(e.to_string()))
}
