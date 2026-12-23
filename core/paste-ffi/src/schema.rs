//! The FFI schema mirrors the domain types. Rust type-checks each field against paste-core.
use paste_core::{
    CardBatchAction, CardCursor, CardMetadata, CardPage, CardSummary, ColorMetadata,
    ContentVersion, DeletePinboardResult, EditableContent, FileImage, FileReference, IgnoreReason,
    ImageTextJob, IngestResult, ItemDetail, ItemKind, ItemUpdateCause, MonitorState, PasteError,
    PasteMode, Pinboard, PinboardColor, PlainTextModifier, QueryFilter, QueryScope,
    QuickPasteModifier, RawClipboardSnapshot, RetentionPolicy, RichFormat, RichPayload, Settings,
    SourceAppSummary, StorageStats, UpdateCheckResult, UpdatePlatform, UpdateRelease,
};
use std::path::PathBuf;

type Count = usize;
type Rgba = [u8; 4];
type Hsl = [f32; 3];

uniffi::custom_type!(Count, u64, { remote, lower: |n| n as u64, try_lift: |n| Ok(n.try_into()?) });
uniffi::custom_type!(PathBuf, String, { remote, lower: |p| p.to_string_lossy().into_owned(), try_lift: |p| Ok(p.into()) });
uniffi::custom_type!(Rgba, Vec<u8>, { remote, lower: |a| a.to_vec(), try_lift: |v| v.try_into().map_err(|_| uniffi::deps::anyhow::anyhow!("expected four RGBA components")) });
uniffi::custom_type!(Hsl, Vec<f32>, { remote, lower: |a| a.to_vec(), try_lift: |v| v.try_into().map_err(|_| uniffi::deps::anyhow::anyhow!("expected three HSL components")) });

#[uniffi::remote(Record)]
struct MonitorState {
    settings: Settings,
    paused: bool,
    image_text_revision: i64,
    #[uniffi(default = 0)]
    clear_generation: i64,
}

#[uniffi::remote(Record)]
struct ImageTextJob {
    id: String,
    blob_hash: String,
    item_generation: i64,
    clear_generation: i64,
    settings_generation: i64,
    retry: bool,
}

#[uniffi::remote(Enum)]
enum ItemUpdateCause {
    Capture,
    LinkMetadata,
}

#[uniffi::remote(Enum)]
enum ItemKind {
    Text,
    Image,
    Files,
    Link,
    Color,
}

#[uniffi::remote(Enum)]
enum RichFormat {
    Rtf,
    Html,
}

#[uniffi::remote(Record)]
struct RichPayload {
    format: RichFormat,
    data: Vec<u8>,
}

#[uniffi::remote(Record)]
struct RawClipboardSnapshot {
    #[uniffi(default = None)]
    expected_clear_generation: Option<i64>,
    source_app_id: String,
    source_app_name: String,
    #[uniffi(default = None)]
    text: Option<String>,
    #[uniffi(default = None)]
    rich: Option<RichPayload>,
    #[uniffi(default = None)]
    image: Option<Vec<u8>>,
    #[uniffi(default = [])]
    files: Vec<Option<String>>,
    #[uniffi(default = [])]
    file_images: Vec<Option<Vec<u8>>>,
    #[uniffi(default = false)]
    concealed: bool,
    #[uniffi(default = false)]
    transient: bool,
    #[uniffi(default = false)]
    auto_generated: bool,
}

#[uniffi::remote(Record)]
struct ColorMetadata {
    hex: String,
    rgba: Rgba,
    /// Degrees, saturation (0..1), lightness (0..1).
    hsl: Hsl,
}

#[uniffi::remote(Enum)]
enum CardMetadata {
    Text {
        characters: Count,
        lines: Count,
        rich_format: Option<RichFormat>,
    },
    Image {
        width: u32,
        height: u32,
        format: String,
    },
    Files {
        count: Count,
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

#[uniffi::remote(Record)]
struct CardSummary {
    #[uniffi(default = None)]
    custom_title: Option<String>,
    #[uniffi(default = [])]
    pinboard_ids: Vec<String>,
    #[uniffi(default = true)]
    in_history: bool,
    id: String,
    kind: ItemKind,
    preview_text: String,
    metadata: CardMetadata,
    thumbnail_path: Option<PathBuf>,
    source_app_id: String,
    source_app_name: String,
    byte_size: u64,
    created_at: i64,
    updated_at: i64,
    #[uniffi(default = 0)]
    content_revision: i64,
}

#[uniffi::remote(Record)]
struct FileReference {
    path: Option<String>,
    exists: bool,
    #[uniffi(default = None)]
    image: Option<FileImage>,
}

#[uniffi::remote(Record)]
struct FileImage {
    blob_path: PathBuf,
    offset: u64,
    length: u64,
    format: String,
}

#[uniffi::remote(Record)]
struct ContentVersion {
    id: String,
    revision: i64,
    clear_generation: i64,
}

#[uniffi::remote(Record)]
struct EditableContent {
    version: ContentVersion,
    detail: ItemDetail,
}

#[uniffi::remote(Enum)]
enum ItemDetail {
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

#[uniffi::remote(Enum)]
enum IgnoreReason {
    Paused,
    Sensitive,
    IgnoredApp,
    TooLarge,
    Empty,
    Unsupported,
}

#[uniffi::remote(Enum)]
enum IngestResult {
    Inserted(CardSummary),
    Bumped(CardSummary),
    Ignored(IgnoreReason),
}

#[uniffi::remote(Enum)]
enum CardCursor {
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

#[uniffi::remote(Enum)]
enum QueryScope {
    History,
    Pinboard { id: String },
    All,
}

#[uniffi::remote(Enum)]
enum PinboardColor {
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

#[uniffi::remote(Enum)]
enum CardBatchAction {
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

#[uniffi::remote(Enum)]
enum DeletePinboardResult {
    Deleted,
    NotEmpty { board: Pinboard },
}

#[uniffi::remote(Record)]
struct Pinboard {
    id: String,
    name: String,
    color: PinboardColor,
    position: i64,
    item_count: u64,
}

#[uniffi::remote(Record)]
struct QueryFilter {
    scope: QueryScope,
    #[uniffi(default = None)]
    query: Option<String>,
    #[uniffi(default = [])]
    kinds: Vec<ItemKind>,
    #[uniffi(default = [])]
    source_app_ids: Vec<String>,
    #[uniffi(default = None)]
    cursor: Option<CardCursor>,
    #[uniffi(default = 50)]
    limit: u32,
}

#[uniffi::remote(Record)]
struct CardPage {
    items: Vec<CardSummary>,
    next_cursor: Option<CardCursor>,
    #[uniffi(default = [])]
    title_only_hit_ids: Vec<String>,
}

#[uniffi::remote(Record)]
struct SourceAppSummary {
    id: String,
    name: String,
    count: u64,
}

#[uniffi::remote(Record)]
struct StorageStats {
    item_count: u64,
    total_bytes: u64,
}

#[uniffi::remote(Enum)]
enum RetentionPolicy {
    Hours24,
    Days7,
    Days30,
    Forever,
    Days365,
    CustomDays { days: u16 },
}

#[uniffi::remote(Enum)]
enum PasteMode {
    PasteToActiveApp,
    CopyToClipboard,
}

#[uniffi::remote(Enum)]
enum QuickPasteModifier {
    Command,
    Control,
    Option,
}

#[uniffi::remote(Enum)]
enum PlainTextModifier {
    Shift,
    Command,
    Control,
    Option,
}

#[uniffi::remote(Record)]
struct Settings {
    retention_policy: RetentionPolicy,
    max_item_bytes: u64,
    ignored_apps: Vec<String>,
    link_previews: bool,
    #[uniffi(default = false)]
    image_text_search: bool,
    sound_enabled: bool,
    launch_at_login: bool,
    /// None selects the host platform's default shortcut.
    shortcut: Option<String>,
    #[uniffi(default = None)]
    stack_shortcut: Option<String>,
    paste_mode: PasteMode,
    always_paste_plain_text: bool,
    #[uniffi(default = false)]
    keep_panel_open_after_adding_to_stack: bool,
    quick_paste_modifier: QuickPasteModifier,
    plain_text_key: PlainTextModifier,
    ignore_concealed: bool,
    ignore_transient: bool,
    show_during_screen_sharing: bool,
    ignored_apps_initialized: bool,
    #[uniffi(default = true)]
    auto_check_updates: bool,
    #[uniffi(default = None)]
    skipped_update_version: Option<String>,
}

#[uniffi::remote(Enum)]
enum UpdatePlatform {
    MacosArm64,
    WindowsX64,
}

#[uniffi::remote(Record)]
struct UpdateRelease {
    version: String,
    tag: String,
    published_at: String,
    release_url: String,
    notes: String,
    asset_name: String,
    asset_url: String,
    asset_sha256: String,
    asset_size: u64,
}

#[uniffi::remote(Enum)]
enum UpdateCheckResult {
    UpToDate,
    UpdateAvailable { release: UpdateRelease },
}

#[uniffi::remote(Error)]
#[uniffi(flat_error)]
enum PasteError {
    NotFound,
    EditConflict,
    DuplicateContent,
    ContentTooLarge,
    InvalidInput(String),
    Storage(String),
    Io(std::io::Error),
    UnsupportedSchema(i64),
    Update(String),
    UpdateCancelled,
}
