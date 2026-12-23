use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ItemKind {
    Text,
    Image,
    Files,
    Link,
    Color,
}

impl ItemKind {
    pub(crate) fn key(self) -> &'static str {
        match self {
            Self::Text => "text",
            Self::Image => "image",
            Self::Files => "files",
            Self::Link => "link",
            Self::Color => "color",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RichFormat {
    Rtf,
    Html,
}

impl RichFormat {
    pub(crate) fn tag(self) -> &'static [u8] {
        match self {
            Self::Html => b"html",
            Self::Rtf => b"rtf",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RichPayload {
    pub format: RichFormat,
    pub data: Vec<u8>,
}

#[derive(Debug, Default, Clone)]
pub struct RawClipboardSnapshot {
    /// Captured before queuing. A clear must also revoke snapshots awaiting ingestion.
    pub expected_clear_generation: Option<i64>,
    pub source_app_id: String,
    pub source_app_name: String,
    pub text: Option<String>,
    pub rich: Option<RichPayload>,
    pub image: Option<Vec<u8>>,
    pub files: Vec<Option<String>>,
    /// Same index as files. Never infer an association from a board-wide image.
    pub file_images: Vec<Option<Vec<u8>>>,
    pub concealed: bool,
    pub transient: bool,
    pub auto_generated: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ColorMetadata {
    pub hex: String,
    pub rgba: [u8; 4],
    /// Degrees, saturation (0..1), lightness (0..1).
    pub hsl: [f32; 3],
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum CardMetadata {
    Text {
        characters: usize,
        lines: usize,
        rich_format: Option<RichFormat>,
    },
    Image {
        width: u32,
        height: u32,
        format: String,
    },
    Files {
        count: usize,
        first_name: String,
    },
    Link {
        domain: String,
        path: String,
        title: Option<String>,
        favicon_blob_hash: Option<String>,
    },
    Color {
        color: ColorMetadata,
    },
}

impl CardMetadata {
    pub fn kind(&self) -> ItemKind {
        match self {
            Self::Text { .. } => ItemKind::Text,
            Self::Image { .. } => ItemKind::Image,
            Self::Files { .. } => ItemKind::Files,
            Self::Link { .. } => ItemKind::Link,
            Self::Color { .. } => ItemKind::Color,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct CardSummary {
    pub custom_title: Option<String>,
    pub pinboard_ids: Vec<String>,
    /// An all-records view needs this to distinguish unpinning from losing the last reference.
    pub in_history: bool,
    pub id: String,
    pub kind: ItemKind,
    pub preview_text: String,
    pub metadata: CardMetadata,
    pub thumbnail_path: Option<PathBuf>,
    pub source_app_id: String,
    pub source_app_name: String,
    pub byte_size: u64,
    pub created_at: i64,
    pub updated_at: i64,
    /// Changes to the payload are independent of the history sort key.
    pub content_revision: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct FileReference {
    pub path: Option<String>,
    pub exists: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<FileImage>,
}

/// A byte range in the card's single immutable payload, read only on delivery.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileImage {
    #[serde(skip)]
    pub blob_path: std::path::PathBuf,
    pub offset: u64,
    pub length: u64,
    pub format: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContentVersion {
    pub id: String,
    pub revision: i64,
    pub clear_generation: i64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct EditableContent {
    pub version: ContentVersion,
    pub detail: ItemDetail,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ItemDetail {
    Text {
        text: String,
        rich: Option<RichPayload>,
    },
    Image {
        path: PathBuf,
        width: u32,
        height: u32,
        format: String,
    },
    Files {
        files: Vec<FileReference>,
    },
    Link {
        url: String,
        domain: String,
        path: String,
        title: Option<String>,
        favicon_blob_hash: Option<String>,
    },
    Color {
        text: String,
        color: ColorMetadata,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum IgnoreReason {
    Paused,
    Sensitive,
    IgnoredApp,
    TooLarge,
    Empty,
    Unsupported,
}

#[derive(Debug, PartialEq)]
pub enum IngestResult {
    Inserted(CardSummary),
    Bumped(CardSummary),
    Ignored(IgnoreReason),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum CardCursor {
    Recent {
        updated_at: i64,
        id: String,
    },
    Pinboard {
        position: i64,
        added_at: i64,
        id: String,
    },
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum QueryScope {
    #[default]
    History,
    Pinboard {
        id: String,
    },
    All,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PinboardColor {
    Red,
    Orange,
    Yellow,
    Green,
    Teal,
    Blue,
    Purple,
    Pink,
    Gray,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum CardBatchAction {
    SetPinboards {
        add_to: Vec<String>,
        remove_from: Vec<String>,
        require_retained: Vec<String>,
    },
    RemoveFromHistory {
        require_retained: Vec<String>,
    },
    DeletePermanently,
    Move {
        pinboard_id: String,
        to_index: u32,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Pinboard {
    pub id: String,
    pub name: String,
    pub color: PinboardColor,
    pub position: i64,
    pub item_count: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeletePinboardResult {
    Deleted,
    NotEmpty { board: Pinboard },
}

#[derive(Debug, Clone, Deserialize)]
#[serde(default)]
pub struct QueryFilter {
    pub scope: QueryScope,
    pub query: Option<String>,
    pub kinds: Vec<ItemKind>,
    pub source_app_ids: Vec<String>,
    pub cursor: Option<CardCursor>,
    pub limit: u32,
}
impl Default for QueryFilter {
    fn default() -> Self {
        Self {
            scope: QueryScope::History,
            query: None,
            kinds: Vec::new(),
            source_app_ids: Vec::new(),
            cursor: None,
            limit: 50,
        }
    }
}

#[derive(Debug, Serialize)]
pub struct CardPage {
    pub items: Vec<CardSummary>,
    pub next_cursor: Option<CardCursor>,
    /// Links on this page that would not match without their indexed title.
    pub title_only_hit_ids: Vec<String>,
}

#[derive(Debug, PartialEq, Eq, Serialize)]
pub struct SourceAppSummary {
    pub id: String,
    pub name: String,
    pub count: u64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
pub struct StorageStats {
    pub item_count: u64,
    pub total_bytes: u64,
}

/// The same card can enter a filtered page after either a copy or a title change.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemUpdateCause {
    Capture,
    LinkMetadata,
}

pub trait EngineEventListener: Send + Sync {
    fn on_item_updated(&self, card: CardSummary, cause: ItemUpdateCause);
    fn on_history_changed(&self);
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub enum RetentionPolicy {
    Hours24,
    Days7,
    #[default]
    Days30,
    Forever,
    Days365,
    CustomDays {
        days: u16,
    },
}

impl RetentionPolicy {
    pub(crate) fn for_storage(self) -> Result<Self> {
        let Self::CustomDays { days } = self else {
            return Ok(self);
        };
        Ok(match days {
            1 => Self::Hours24,
            7 => Self::Days7,
            30 => Self::Days30,
            365 => Self::Days365,
            2..=364 => self,
            _ => {
                return Err(PasteError::InvalidInput(
                    "retention must be 1 to 365 days".into(),
                ));
            }
        })
    }

    pub(crate) fn millis(self) -> Option<i64> {
        let days = match self {
            Self::Hours24 => 1,
            Self::Days7 => 7,
            Self::Days30 => 30,
            Self::Days365 => 365,
            Self::Forever => return None,
            Self::CustomDays { days } => i64::from(days),
        };
        Some(days * 86_400_000)
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PasteMode {
    #[default]
    PasteToActiveApp,
    CopyToClipboard,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum QuickPasteModifier {
    #[default]
    Command,
    Control,
    Option,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PlainTextModifier {
    #[default]
    Shift,
    Command,
    Control,
    Option,
}

/// A single database snapshot for the resident clipboard monitor.
#[derive(Serialize)]
pub struct MonitorState {
    pub settings: Settings,
    pub paused: bool,
    pub image_text_revision: i64,
    pub clear_generation: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Settings {
    pub retention_policy: RetentionPolicy,
    pub max_item_bytes: u64,
    pub ignored_apps: Vec<String>,
    pub link_previews: bool,
    pub image_text_search: bool,
    pub sound_enabled: bool,
    pub launch_at_login: bool,
    /// None selects the host platform's default shortcut.
    pub shortcut: Option<String>,
    pub stack_shortcut: Option<String>,
    pub paste_mode: PasteMode,
    pub always_paste_plain_text: bool,
    pub keep_panel_open_after_adding_to_stack: bool,
    pub quick_paste_modifier: QuickPasteModifier,
    pub plain_text_key: PlainTextModifier,
    pub ignore_concealed: bool,
    pub ignore_transient: bool,
    pub show_during_screen_sharing: bool,
    pub ignored_apps_initialized: bool,
    pub auto_check_updates: bool,
    pub skipped_update_version: Option<String>,
}
impl Default for Settings {
    fn default() -> Self {
        Self {
            retention_policy: RetentionPolicy::Days30,
            max_item_bytes: 50 * 1024 * 1024,
            ignored_apps: Vec::new(),
            link_previews: true,
            image_text_search: false,
            sound_enabled: false,
            launch_at_login: false,
            shortcut: None,
            stack_shortcut: None,
            paste_mode: PasteMode::PasteToActiveApp,
            always_paste_plain_text: false,
            keep_panel_open_after_adding_to_stack: false,
            quick_paste_modifier: QuickPasteModifier::Command,
            plain_text_key: PlainTextModifier::Shift,
            ignore_concealed: true,
            ignore_transient: true,
            show_during_screen_sharing: false,
            ignored_apps_initialized: false,
            auto_check_updates: true,
            skipped_update_version: None,
        }
    }
}

// A missing shortcut leaves it unchanged, while an explicit null restores the default.
fn shortcut_override<'de, D: serde::Deserializer<'de>>(
    value: D,
) -> std::result::Result<Option<Option<String>>, D::Error> {
    Option::deserialize(value).map(Some)
}

#[derive(Debug, Default, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct SettingsPatch {
    pub retention_policy: Option<RetentionPolicy>,
    pub max_item_bytes: Option<u64>,
    pub ignored_apps: Option<Vec<String>>,
    pub link_previews: Option<bool>,
    pub image_text_search: Option<bool>,
    pub sound_enabled: Option<bool>,
    pub launch_at_login: Option<bool>,
    #[serde(deserialize_with = "shortcut_override")]
    pub shortcut: Option<Option<String>>,
    #[serde(deserialize_with = "shortcut_override")]
    pub stack_shortcut: Option<Option<String>>,
    pub paste_mode: Option<PasteMode>,
    pub always_paste_plain_text: Option<bool>,
    pub keep_panel_open_after_adding_to_stack: Option<bool>,
    pub quick_paste_modifier: Option<QuickPasteModifier>,
    pub plain_text_key: Option<PlainTextModifier>,
    pub ignore_concealed: Option<bool>,
    pub ignore_transient: Option<bool>,
    pub show_during_screen_sharing: Option<bool>,
    pub ignored_apps_initialized: Option<bool>,
    pub auto_check_updates: Option<bool>,
    #[serde(deserialize_with = "shortcut_override")]
    pub skipped_update_version: Option<Option<String>>,
}
impl SettingsPatch {
    pub(crate) fn apply(self, old: Settings) -> Settings {
        Settings {
            retention_policy: self.retention_policy.unwrap_or(old.retention_policy),
            max_item_bytes: self.max_item_bytes.unwrap_or(old.max_item_bytes),
            ignored_apps: self.ignored_apps.unwrap_or(old.ignored_apps),
            link_previews: self.link_previews.unwrap_or(old.link_previews),
            image_text_search: self.image_text_search.unwrap_or(old.image_text_search),
            sound_enabled: self.sound_enabled.unwrap_or(old.sound_enabled),
            launch_at_login: self.launch_at_login.unwrap_or(old.launch_at_login),
            shortcut: self.shortcut.unwrap_or(old.shortcut),
            stack_shortcut: self.stack_shortcut.unwrap_or(old.stack_shortcut),
            paste_mode: self.paste_mode.unwrap_or(old.paste_mode),
            always_paste_plain_text: self
                .always_paste_plain_text
                .unwrap_or(old.always_paste_plain_text),
            keep_panel_open_after_adding_to_stack: self
                .keep_panel_open_after_adding_to_stack
                .unwrap_or(old.keep_panel_open_after_adding_to_stack),
            quick_paste_modifier: self
                .quick_paste_modifier
                .unwrap_or(old.quick_paste_modifier),
            plain_text_key: self.plain_text_key.unwrap_or(old.plain_text_key),
            ignore_concealed: self.ignore_concealed.unwrap_or(old.ignore_concealed),
            ignore_transient: self.ignore_transient.unwrap_or(old.ignore_transient),
            show_during_screen_sharing: self
                .show_during_screen_sharing
                .unwrap_or(old.show_during_screen_sharing),
            ignored_apps_initialized: self
                .ignored_apps_initialized
                .unwrap_or(old.ignored_apps_initialized),
            auto_check_updates: self.auto_check_updates.unwrap_or(old.auto_check_updates),
            skipped_update_version: self
                .skipped_update_version
                .unwrap_or(old.skipped_update_version),
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum PasteError {
    #[error("item not found")]
    NotFound,
    #[error("content changed or removed")]
    EditConflict,
    #[error("content already exists")]
    DuplicateContent,
    #[error("content exceeds item size limit")]
    ContentTooLarge,
    #[error("invalid input: {0}")]
    InvalidInput(String),
    #[error("storage error: {0}")]
    Storage(String),
    #[error(transparent)]
    Io(#[from] std::io::Error),
    #[error("unsupported database schema version {0}")]
    UnsupportedSchema(i64),
    #[error("update error: {0}")]
    Update(String),
    #[error("update cancelled")]
    UpdateCancelled,
}
impl From<rusqlite::Error> for PasteError {
    fn from(e: rusqlite::Error) -> Self {
        match e {
            rusqlite::Error::QueryReturnedNoRows => Self::NotFound,
            _ => Self::Storage(e.to_string()),
        }
    }
}
impl From<serde_json::Error> for PasteError {
    fn from(e: serde_json::Error) -> Self {
        Self::Storage(e.to_string())
    }
}
impl From<image::ImageError> for PasteError {
    fn from(e: image::ImageError) -> Self {
        Self::InvalidInput(e.to_string())
    }
}
pub type Result<T> = std::result::Result<T, PasteError>;
