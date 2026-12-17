//! Stable release update checking, Ed25519 manifest verification, and streaming download.
use crate::{PasteError, Result};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use ring::{
    digest::{Context, SHA256},
    signature::{ED25519, UnparsedPublicKey},
};
use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File},
    future::Future,
    io::Write,
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use url::Url;

pub const DEFAULT_MANIFEST_URL: &str =
    "https://github.com/mangatal/plio/releases/latest/download/update-manifest.json";

const MANIFEST_SCHEMA: u32 = 1;
const MAX_MANIFEST_BYTES: usize = 512 * 1024;
const MAX_SIGNATURE_BYTES: usize = 1024;
const MAX_ASSET_BYTES: u64 = 512 * 1024 * 1024;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const MANIFEST_TIMEOUT: Duration = Duration::from_secs(20);
const DOWNLOAD_TIMEOUT: Duration = Duration::from_secs(600);
const USER_AGENT: &str = "Plio-Updater";

// Standard ASN.1 SubjectPublicKeyInfo prefix for a 32-byte Ed25519 public key.
const ED25519_SPKI_PREFIX: &[u8] = &[
    0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00,
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpdatePlatform {
    MacosArm64,
    WindowsX64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateRelease {
    pub version: String,
    pub tag: String,
    pub published_at: String,
    pub release_url: String,
    pub notes: String,
    pub asset_name: String,
    pub asset_url: String,
    pub asset_sha256: String,
    pub asset_size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum UpdateCheckResult {
    UpToDate,
    UpdateAvailable { release: UpdateRelease },
}

#[derive(Debug, Deserialize)]
struct ManifestDocument {
    schema: u32,
    version: String,
    tag: String,
    published_at: String,
    release_url: String,
    notes: String,
    #[serde(default)]
    min_db_schema: Option<i64>,
    assets: ManifestAssets,
}

#[derive(Debug, Deserialize)]
struct ManifestAssets {
    macos_arm64: Option<ManifestAsset>,
    windows_x64: Option<ManifestAsset>,
}

#[derive(Debug, Deserialize)]
struct ManifestAsset {
    name: String,
    url: String,
    sha256: String,
    size: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct VersionKey {
    major: u32,
    minor: u32,
    patch: u32,
    channel: u8, // 0 = beta, 1 = rc, 2 = stable
    prerelease: u32,
}

trait UpdateTransport {
    fn get(
        &self,
        url: Url,
        timeout: Duration,
    ) -> impl Future<Output = Result<(reqwest::Response, Url)>>;
}

struct ReqwestTransport;

impl UpdateTransport for ReqwestTransport {
    async fn get(&self, url: Url, timeout: Duration) -> Result<(reqwest::Response, Url)> {
        let client = reqwest::Client::builder()
            .user_agent(USER_AGENT)
            .connect_timeout(CONNECT_TIMEOUT)
            .timeout(timeout)
            .redirect(reqwest::redirect::Policy::limited(10))
            .build()
            .map_err(|e| PasteError::Update(format!("failed to create HTTP client: {e}")))?;
        let response = client
            .get(url)
            .send()
            .await
            .map_err(|e| PasteError::Update(format!("network request failed: {e}")))?;
        let final_url = response.url().clone();
        Ok((response, final_url))
    }
}

fn parse_numeric_part(part: &str, max: u32) -> Option<u32> {
    if part.is_empty() || (part.len() > 1 && part.starts_with('0')) {
        return None;
    }
    if !part.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let value: u32 = part.parse().ok()?;
    (value <= max).then_some(value)
}

fn parse_version_key(raw: &str) -> Option<VersionKey> {
    let trimmed = raw.trim().strip_prefix('v').unwrap_or(raw.trim());
    let (core, pre) = match trimmed.split_once('-') {
        Some((core, pre)) => (core, Some(pre)),
        None => (trimmed, None),
    };
    let mut parts = core.split('.');
    let major = parse_numeric_part(parts.next()?, 65534)?;
    let minor = parse_numeric_part(parts.next()?, 65534)?;
    let patch = parse_numeric_part(parts.next()?, 65534)?;
    if parts.next().is_some() {
        return None;
    }
    let (channel, prerelease) = match pre {
        None => (2, 0),
        Some(pre) => {
            let (kind, num_str) = pre.split_once('.')?;
            let rank = match kind {
                "beta" => 0,
                "rc" => 1,
                _ => return None,
            };
            let number = parse_numeric_part(num_str, u32::MAX)?;
            if number == 0 {
                return None;
            }
            (rank, number)
        }
    };
    Some(VersionKey {
        major,
        minor,
        patch,
        channel,
        prerelease,
    })
}

fn is_valid_stable_version(raw: &str) -> bool {
    match parse_version_key(raw) {
        Some(key) => key.channel == 2 && (key.major != 0 || key.minor != 0 || key.patch != 0),
        None => false,
    }
}

pub fn default_manifest_url() -> String {
    if let Ok(value) = std::env::var("PLIO_UPDATE_MANIFEST_URL") {
        let trimmed = value.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    if let Some(compiled) = option_env!("PLIO_UPDATE_MANIFEST_URL") {
        let trimmed = compiled.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    DEFAULT_MANIFEST_URL.to_string()
}

fn configured_public_key(override_key: Option<&str>) -> Option<String> {
    if let Some(value) = override_key {
        let trimmed = value.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    if let Some(compiled) = option_env!("PLIO_UPDATE_PUBLIC_KEY") {
        let trimmed = compiled.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    None
}

fn decode_ed25519_public_key(input: &str) -> Result<[u8; 32]> {
    let cleaned = if input.contains("BEGIN PUBLIC KEY") {
        input
            .lines()
            .filter(|line| !line.trim().starts_with("-----"))
            .collect::<String>()
    } else {
        input.trim().to_string()
    };
    let decoded = STANDARD
        .decode(cleaned.as_bytes())
        .map_err(|_| PasteError::Update("invalid Ed25519 public key encoding".into()))?;
    if decoded.len() == 32 {
        let mut key = [0u8; 32];
        key.copy_from_slice(&decoded);
        return Ok(key);
    }
    if decoded.len() == ED25519_SPKI_PREFIX.len() + 32 && decoded.starts_with(ED25519_SPKI_PREFIX) {
        let mut key = [0u8; 32];
        key.copy_from_slice(&decoded[ED25519_SPKI_PREFIX.len()..]);
        return Ok(key);
    }
    Err(PasteError::Update(
        "Ed25519 public key must be 32 raw bytes or SPKI DER".into(),
    ))
}

fn is_loopback_host(url: &Url) -> bool {
    matches!(url.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"))
}

fn validate_manifest_url(raw: &str) -> Result<Url> {
    let url =
        Url::parse(raw).map_err(|e| PasteError::Update(format!("invalid manifest URL: {e}")))?;
    let allowed = url.scheme() == "https" || (url.scheme() == "http" && is_loopback_host(&url));
    if !allowed {
        return Err(PasteError::Update("manifest URL must use HTTPS".into()));
    }
    Ok(url)
}

fn is_trusted_release_host(host: &str) -> bool {
    let lower = host.to_ascii_lowercase();
    lower == "github.com"
        || lower == "objects.githubusercontent.com"
        || lower == "release-assets.githubusercontent.com"
        || lower.ends_with(".githubusercontent.com")
}

fn validate_asset_url(raw: &str, manifest_url: &Url) -> Result<Url> {
    let url =
        Url::parse(raw).map_err(|e| PasteError::Update(format!("invalid download URL: {e}")))?;
    if url.scheme() == "http" && is_loopback_host(&url) && is_loopback_host(manifest_url) {
        return Ok(url);
    }
    if url.scheme() != "https" {
        return Err(PasteError::Update("download URL must use HTTPS".into()));
    }
    let Some(host) = url.host_str() else {
        return Err(PasteError::Update("download URL is missing host".into()));
    };
    let same_host = manifest_url
        .host_str()
        .is_some_and(|m| m.eq_ignore_ascii_case(host));
    if !same_host && !is_trusted_release_host(host) {
        return Err(PasteError::Update(format!(
            "untrusted download host: {host}"
        )));
    }
    Ok(url)
}

fn validate_release_url(raw: &str, manifest_url: &Url) -> Result<Url> {
    validate_asset_url(raw, manifest_url)
}

fn signature_url_for(manifest_url: &Url) -> Url {
    let mut sig = manifest_url.clone();
    let new_path = format!("{}.sig", sig.path());
    sig.set_path(&new_path);
    sig
}

fn validate_sha256_hex(raw: &str) -> Result<String> {
    let normalized = raw.trim().to_ascii_lowercase();
    if normalized.len() != 64
        || !normalized
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
    {
        return Err(PasteError::Update("invalid asset SHA-256 digest".into()));
    }
    Ok(normalized)
}

fn build_runtime() -> Result<tokio::runtime::Runtime> {
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| PasteError::Update(format!("failed to create updater runtime: {e}")))
}

async fn read_bounded(mut response: reqwest::Response, max_bytes: usize) -> Result<Vec<u8>> {
    if let Some(len) = response.content_length()
        && len > max_bytes as u64
    {
        return Err(PasteError::Update("response exceeds size limit".into()));
    }
    let mut body = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|e| PasteError::Update(format!("network read failed: {e}")))?
    {
        if body.len().saturating_add(chunk.len()) > max_bytes {
            return Err(PasteError::Update("response exceeds size limit".into()));
        }
        body.extend_from_slice(&chunk);
    }
    Ok(body)
}

fn verify_manifest_signature(
    manifest_bytes: &[u8],
    sig_text: &str,
    pubkey: &[u8; 32],
) -> Result<()> {
    let sig_bytes = STANDARD
        .decode(sig_text.trim().as_bytes())
        .map_err(|_| PasteError::Update("invalid manifest signature encoding".into()))?;
    if sig_bytes.len() != 64 {
        return Err(PasteError::Update(
            "manifest signature length is invalid".into(),
        ));
    }
    UnparsedPublicKey::new(&ED25519, pubkey)
        .verify(manifest_bytes, &sig_bytes)
        .map_err(|_| PasteError::Update("manifest signature verification failed".into()))
}

pub fn check_for_update(
    current_version: &str,
    platform: UpdatePlatform,
    manifest_url: Option<&str>,
    public_key_override: Option<&str>,
) -> Result<UpdateCheckResult> {
    check_for_update_with(
        &ReqwestTransport,
        current_version,
        platform,
        manifest_url,
        public_key_override,
    )
}

fn check_for_update_with<T: UpdateTransport>(
    transport: &T,
    current_version: &str,
    platform: UpdatePlatform,
    manifest_url: Option<&str>,
    public_key_override: Option<&str>,
) -> Result<UpdateCheckResult> {
    let current_key = parse_version_key(current_version).ok_or_else(|| {
        PasteError::InvalidInput(format!("invalid current version: {current_version}"))
    })?;
    let resolved_url = manifest_url
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
        .unwrap_or_else(default_manifest_url);
    let url = validate_manifest_url(&resolved_url)?;
    let pubkey = configured_public_key(public_key_override)
        .map(|k| decode_ed25519_public_key(&k))
        .transpose()?;

    let runtime = build_runtime()?;
    let (manifest_bytes, final_url) = runtime.block_on(async {
        let (response, final_url) = transport.get(url, MANIFEST_TIMEOUT).await?;
        if !response.status().is_success() {
            return Err(PasteError::Update(format!(
                "update manifest request failed with HTTP {}",
                response.status().as_u16()
            )));
        }
        let bytes = read_bounded(response, MAX_MANIFEST_BYTES).await?;
        if let Some(ref key) = pubkey {
            let sig_url = signature_url_for(&final_url);
            let (sig_resp, _) = transport.get(sig_url, MANIFEST_TIMEOUT).await?;
            if !sig_resp.status().is_success() {
                return Err(PasteError::Update(format!(
                    "manifest signature request failed with HTTP {}",
                    sig_resp.status().as_u16()
                )));
            }
            let sig_bytes = read_bounded(sig_resp, MAX_SIGNATURE_BYTES).await?;
            let sig_text = std::str::from_utf8(&sig_bytes)
                .map_err(|_| PasteError::Update("manifest signature is not valid UTF-8".into()))?;
            verify_manifest_signature(&bytes, sig_text, key)?;
        }
        Ok::<_, PasteError>((bytes, final_url))
    })?;

    parse_and_compare_manifest(&manifest_bytes, &final_url, current_key, platform)
}

fn parse_and_compare_manifest(
    manifest_bytes: &[u8],
    manifest_url: &Url,
    current_key: VersionKey,
    platform: UpdatePlatform,
) -> Result<UpdateCheckResult> {
    let doc: ManifestDocument = serde_json::from_slice(manifest_bytes)
        .map_err(|e| PasteError::Update(format!("invalid update manifest JSON: {e}")))?;
    if doc.schema != MANIFEST_SCHEMA {
        return Err(PasteError::Update(format!(
            "unsupported update manifest schema {}",
            doc.schema
        )));
    }
    if let Some(min_db) = doc.min_db_schema
        && min_db < 1
    {
        return Err(PasteError::Update(
            "invalid min_db_schema in manifest".into(),
        ));
    }
    // Stable-only updates: reject prerelease manifests even if misconfigured upstream.
    if !is_valid_stable_version(&doc.version) {
        return Ok(UpdateCheckResult::UpToDate);
    }
    let remote_key = parse_version_key(&doc.version)
        .ok_or_else(|| PasteError::Update("invalid version in manifest".into()))?;
    if remote_key <= current_key {
        return Ok(UpdateCheckResult::UpToDate);
    }
    let expected_tag = format!("v{}", doc.version);
    if doc.tag != expected_tag {
        return Err(PasteError::Update(format!(
            "manifest tag {} does not match version {}",
            doc.tag, doc.version
        )));
    }
    let asset = match platform {
        UpdatePlatform::MacosArm64 => doc.assets.macos_arm64,
        UpdatePlatform::WindowsX64 => doc.assets.windows_x64,
    }
    .ok_or_else(|| {
        PasteError::Update("release does not contain an asset for this platform".into())
    })?;

    if asset.name.is_empty()
        || asset.name.contains('/')
        || asset.name.contains('\\')
        || asset.name.contains("..")
    {
        return Err(PasteError::Update(
            "invalid asset filename in manifest".into(),
        ));
    }
    if asset.size == 0 || asset.size > MAX_ASSET_BYTES {
        return Err(PasteError::Update(
            "asset size out of allowed bounds".into(),
        ));
    }
    let asset_url = validate_asset_url(&asset.url, manifest_url)?;
    let release_url = validate_release_url(&doc.release_url, manifest_url)?;
    let sha256 = validate_sha256_hex(&asset.sha256)?;

    Ok(UpdateCheckResult::UpdateAvailable {
        release: UpdateRelease {
            version: doc.version,
            tag: doc.tag,
            published_at: doc.published_at,
            release_url: release_url.to_string(),
            notes: doc.notes,
            asset_name: asset.name,
            asset_url: asset_url.to_string(),
            asset_sha256: sha256,
            asset_size: asset.size,
        },
    })
}

struct PartGuard {
    path: PathBuf,
    armed: bool,
}

impl PartGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }
    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for PartGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

fn to_hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &byte in bytes {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

pub fn download_update<F>(
    release: &UpdateRelease,
    destination: &Path,
    cancel: &AtomicBool,
    on_progress: F,
) -> Result<PathBuf>
where
    F: FnMut(u64, u64),
{
    download_update_with(&ReqwestTransport, release, destination, cancel, on_progress)
}

fn download_update_with<T: UpdateTransport, F>(
    transport: &T,
    release: &UpdateRelease,
    destination: &Path,
    cancel: &AtomicBool,
    mut on_progress: F,
) -> Result<PathBuf>
where
    F: FnMut(u64, u64),
{
    if cancel.load(Ordering::Acquire) {
        return Err(PasteError::UpdateCancelled);
    }
    if release.asset_size == 0 || release.asset_size > MAX_ASSET_BYTES {
        return Err(PasteError::Update(
            "asset size out of allowed bounds".into(),
        ));
    }
    let expected_sha256 = validate_sha256_hex(&release.asset_sha256)?;
    let url = Url::parse(&release.asset_url)
        .map_err(|e| PasteError::Update(format!("invalid download URL: {e}")))?;
    let allowed = url.scheme() == "https" || (url.scheme() == "http" && is_loopback_host(&url));
    if !allowed {
        return Err(PasteError::Update("download URL must use HTTPS".into()));
    }

    let parent = destination
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| {
            PasteError::InvalidInput("download destination has no parent directory".into())
        })?;
    fs::create_dir_all(parent)?;

    let file_name = destination
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .ok_or_else(|| PasteError::InvalidInput("download destination has no filename".into()))?;
    let part_path = parent.join(format!(".{file_name}.{}.part", std::process::id()));
    let mut guard = PartGuard::new(part_path.clone());

    let runtime = build_runtime()?;
    runtime.block_on(async {
        let (mut response, _) = transport.get(url, DOWNLOAD_TIMEOUT).await?;
        if !response.status().is_success() {
            return Err(PasteError::Update(format!(
                "update download failed with HTTP {}",
                response.status().as_u16()
            )));
        }
        if let Some(len) = response.content_length()
            && len != release.asset_size
        {
            return Err(PasteError::Update(format!(
                "download size mismatch: server reported {len} bytes, expected {}",
                release.asset_size
            )));
        }

        let mut file = File::create(&part_path)?;
        let mut hasher = Context::new(&SHA256);
        let mut downloaded: u64 = 0;
        on_progress(0, release.asset_size);

        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| PasteError::Update(format!("download stream failed: {e}")))?
        {
            if cancel.load(Ordering::Acquire) {
                return Err(PasteError::UpdateCancelled);
            }
            downloaded = downloaded
                .checked_add(chunk.len() as u64)
                .ok_or_else(|| PasteError::Update("download size overflow".into()))?;
            if downloaded > release.asset_size {
                return Err(PasteError::Update(
                    "downloaded file exceeded expected size".into(),
                ));
            }
            file.write_all(&chunk)?;
            hasher.update(&chunk);
            on_progress(downloaded, release.asset_size);
        }

        file.sync_all()?;
        drop(file);

        if downloaded != release.asset_size {
            return Err(PasteError::Update(format!(
                "incomplete download: received {downloaded} of {} bytes",
                release.asset_size
            )));
        }
        let actual_sha256 = to_hex_lower(hasher.finish().as_ref());
        if actual_sha256 != expected_sha256 {
            return Err(PasteError::Update(
                "downloaded file SHA-256 verification failed".into(),
            ));
        }
        Ok::<_, PasteError>(())
    })?;

    if destination.exists() {
        let _ = fs::remove_file(destination);
    }
    fs::rename(&part_path, destination)?;
    guard.disarm();
    Ok(destination.to_path_buf())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::{
        rand::SystemRandom,
        signature::{Ed25519KeyPair, KeyPair},
    };
    use std::collections::HashMap;

    struct MockTransport {
        routes: HashMap<String, (http::StatusCode, Vec<u8>, Option<String>)>,
    }

    impl MockTransport {
        fn new() -> Self {
            Self {
                routes: HashMap::new(),
            }
        }
        fn route(mut self, url: &str, body: Vec<u8>) -> Self {
            self.routes
                .insert(url.to_string(), (http::StatusCode::OK, body, None));
            self
        }
        fn redirect(mut self, url: &str, final_url: &str, body: Vec<u8>) -> Self {
            self.routes.insert(
                url.to_string(),
                (http::StatusCode::OK, body, Some(final_url.to_string())),
            );
            self
        }
    }

    impl UpdateTransport for MockTransport {
        async fn get(&self, url: Url, _: Duration) -> Result<(reqwest::Response, Url)> {
            let key = url.to_string();
            let Some((status, body, final_url)) = self.routes.get(&key) else {
                let resp = http::Response::builder()
                    .status(http::StatusCode::NOT_FOUND)
                    .body(Vec::new())
                    .unwrap();
                return Ok((resp.into(), url));
            };
            let resolved = final_url
                .as_deref()
                .map(|u| Url::parse(u).unwrap())
                .unwrap_or(url);
            let resp = http::Response::builder()
                .status(*status)
                .header(http::header::CONTENT_LENGTH, body.len())
                .body(body.clone())
                .unwrap();
            Ok((resp.into(), resolved))
        }
    }

    fn sha256_hex(data: &[u8]) -> String {
        let mut ctx = Context::new(&SHA256);
        ctx.update(data);
        to_hex_lower(ctx.finish().as_ref())
    }

    #[test]
    fn version_comparison_matches_release_rules() {
        assert!(parse_version_key("1.1.0") > parse_version_key("1.0.9"));
        assert!(parse_version_key("1.1.0") > parse_version_key("1.1.0-rc.2"));
        assert!(parse_version_key("1.1.0-rc.1") > parse_version_key("1.1.0-beta.9"));
        assert!(parse_version_key("1.0.0") > parse_version_key("0.0.0"));
        assert!(is_valid_stable_version("1.0.0"));
        assert!(!is_valid_stable_version("0.0.0"));
        assert!(!is_valid_stable_version("1.1.0-beta.1"));
        assert!(!is_valid_stable_version("1.1.0-rc.1"));
        assert!(parse_version_key("v01.0.0").is_none());
    }

    #[test]
    fn check_and_download_with_ed25519_verification_and_redirect() {
        let payload = b"plio-test-binary-payload-for-updater".repeat(256);
        let payload_sha = sha256_hex(&payload);
        let rng = SystemRandom::new();
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let key_pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let pubkey_b64 = STANDARD.encode(key_pair.public_key().as_ref());

        let latest_url =
            "https://github.com/mangatal/plio/releases/latest/download/update-manifest.json";
        let resolved_url =
            "https://github.com/mangatal/plio/releases/download/v1.2.0/update-manifest.json";
        let sig_url =
            "https://github.com/mangatal/plio/releases/download/v1.2.0/update-manifest.json.sig";
        let asset_url =
            "https://github.com/mangatal/plio/releases/download/v1.2.0/Plio-1.2.0-macOS-arm64.zip";

        let manifest = serde_json::json!({
            "schema": 1,
            "version": "1.2.0",
            "tag": "v1.2.0",
            "published_at": "2026-12-17T00:00:00Z",
            "release_url": "https://github.com/mangatal/plio/releases/tag/v1.2.0",
            "notes": "### 新功能\n\n- 支持点击更新自动安装",
            "min_db_schema": 7,
            "assets": {
                "macos_arm64": {
                    "name": "Plio-1.2.0-macOS-arm64.zip",
                    "url": asset_url,
                    "sha256": payload_sha,
                    "size": payload.len()
                },
                "windows_x64": {
                    "name": "Plio-1.2.0-Windows-x64.exe",
                    "url": "https://github.com/mangatal/plio/releases/download/v1.2.0/Plio-1.2.0-Windows-x64.exe",
                    "sha256": payload_sha,
                    "size": payload.len()
                }
            }
        });
        let manifest_bytes = serde_json::to_vec(&manifest).unwrap();
        let sig_b64 = STANDARD.encode(key_pair.sign(&manifest_bytes).as_ref());

        let transport = MockTransport::new()
            .redirect(latest_url, resolved_url, manifest_bytes)
            .route(sig_url, sig_b64.into_bytes())
            .route(asset_url, payload.clone());

        let checked = check_for_update_with(
            &transport,
            "1.0.0",
            UpdatePlatform::MacosArm64,
            Some(latest_url),
            Some(&pubkey_b64),
        )
        .unwrap();
        let UpdateCheckResult::UpdateAvailable { release } = checked else {
            panic!("expected update available");
        };
        assert_eq!(release.version, "1.2.0");
        assert_eq!(release.asset_name, "Plio-1.2.0-macOS-arm64.zip");

        let same = check_for_update_with(
            &transport,
            "1.2.0",
            UpdatePlatform::MacosArm64,
            Some(latest_url),
            Some(&pubkey_b64),
        )
        .unwrap();
        assert_eq!(same, UpdateCheckResult::UpToDate);

        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("Plio.zip");
        let cancel = AtomicBool::new(false);
        let mut updates = Vec::new();
        let saved = download_update_with(&transport, &release, &dest, &cancel, |got, total| {
            updates.push((got, total));
        })
        .unwrap();
        assert_eq!(saved, dest);
        assert_eq!(fs::read(&dest).unwrap(), payload);
        assert_eq!(
            updates.last().copied(),
            Some((payload.len() as u64, payload.len() as u64))
        );
    }

    #[test]
    fn tampered_signature_corrupt_download_and_cancel_are_rejected() {
        let payload = b"corrupt-payload-check";
        let manifest_url =
            "https://github.com/mangatal/plio/releases/download/v1.3.0/update-manifest.json";
        let sig_url =
            "https://github.com/mangatal/plio/releases/download/v1.3.0/update-manifest.json.sig";
        let asset_url =
            "https://github.com/mangatal/plio/releases/download/v1.3.0/Plio-1.3.0-Windows-x64.exe";
        let manifest_bytes = serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "version": "1.3.0",
            "tag": "v1.3.0",
            "published_at": "2026-12-17T00:00:00Z",
            "release_url": "https://github.com/mangatal/plio/releases/tag/v1.3.0",
            "notes": "notes",
            "assets": {
                "windows_x64": {
                    "name": "Plio-1.3.0-Windows-x64.exe",
                    "url": asset_url,
                    "sha256": sha256_hex(payload),
                    "size": payload.len()
                }
            }
        }))
        .unwrap();

        let transport = MockTransport::new()
            .route(manifest_url, manifest_bytes)
            .route(sig_url, STANDARD.encode([0u8; 64]).into_bytes())
            .route(asset_url, b"wrong-bytes-here-1234".to_vec());

        let rng = SystemRandom::new();
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let key_pair = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let pubkey_b64 = STANDARD.encode(key_pair.public_key().as_ref());

        let err = check_for_update_with(
            &transport,
            "1.0.0",
            UpdatePlatform::WindowsX64,
            Some(manifest_url),
            Some(&pubkey_b64),
        )
        .unwrap_err();
        assert!(err.to_string().contains("signature verification failed"));

        let dir = tempfile::tempdir().unwrap();
        let dest = dir.path().join("Plio.exe");
        let release = UpdateRelease {
            version: "1.3.0".into(),
            tag: "v1.3.0".into(),
            published_at: "2026-12-17T00:00:00Z".into(),
            release_url: "https://github.com/mangatal/plio/releases/tag/v1.3.0".into(),
            notes: String::new(),
            asset_name: "Plio-1.3.0-Windows-x64.exe".into(),
            asset_url: asset_url.into(),
            asset_sha256: sha256_hex(payload),
            asset_size: payload.len() as u64,
        };
        let cancel = AtomicBool::new(false);
        let dl_err =
            download_update_with(&transport, &release, &dest, &cancel, |_, _| {}).unwrap_err();
        assert!(dl_err.to_string().contains("SHA-256 verification failed"));
        assert!(!dest.exists());
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 0);

        let cancelled = AtomicBool::new(true);
        let cancel_err =
            download_update_with(&transport, &release, &dest, &cancelled, |_, _| {}).unwrap_err();
        assert!(matches!(cancel_err, PasteError::UpdateCancelled));
    }

    #[test]
    fn prerelease_manifest_and_untrusted_hosts_are_rejected() {
        let payload = b"beta-bytes";
        let manifest_url = Url::parse(DEFAULT_MANIFEST_URL).unwrap();
        let prerelease_bytes = serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "version": "1.2.0-beta.1",
            "tag": "v1.2.0-beta.1",
            "published_at": "2026-12-17T00:00:00Z",
            "release_url": "https://github.com/mangatal/plio/releases/tag/v1.2.0-beta.1",
            "notes": "beta",
            "assets": {
                "macos_arm64": {
                    "name": "Plio-1.2.0-beta.1-macOS-arm64.zip",
                    "url": "https://github.com/mangatal/plio/releases/download/v1.2.0-beta.1/Plio-1.2.0-beta.1-macOS-arm64.zip",
                    "sha256": sha256_hex(payload),
                    "size": payload.len()
                }
            }
        }))
        .unwrap();
        let res = parse_and_compare_manifest(
            &prerelease_bytes,
            &manifest_url,
            parse_version_key("1.0.0").unwrap(),
            UpdatePlatform::MacosArm64,
        )
        .unwrap();
        assert_eq!(res, UpdateCheckResult::UpToDate);

        let untrusted_bytes = serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "version": "1.2.0",
            "tag": "v1.2.0",
            "published_at": "2026-12-17T00:00:00Z",
            "release_url": "https://github.com/mangatal/plio/releases/tag/v1.2.0",
            "notes": "stable",
            "assets": {
                "macos_arm64": {
                    "name": "Plio-1.2.0-macOS-arm64.zip",
                    "url": "https://evil.example/Plio.zip",
                    "sha256": sha256_hex(payload),
                    "size": payload.len()
                }
            }
        }))
        .unwrap();
        let err = parse_and_compare_manifest(
            &untrusted_bytes,
            &manifest_url,
            parse_version_key("1.0.0").unwrap(),
            UpdatePlatform::MacosArm64,
        )
        .unwrap_err();
        assert!(err.to_string().contains("untrusted download host"));
    }

    #[test]
    fn spki_and_pem_public_keys_decode() {
        let raw = [7u8; 32];
        assert_eq!(
            decode_ed25519_public_key(&STANDARD.encode(raw)).unwrap(),
            raw
        );
        let mut spki = ED25519_SPKI_PREFIX.to_vec();
        spki.extend_from_slice(&raw);
        let pem = format!(
            "-----BEGIN PUBLIC KEY-----\n{}\n-----END PUBLIC KEY-----\n",
            STANDARD.encode(&spki)
        );
        assert_eq!(decode_ed25519_public_key(&pem).unwrap(), raw);
    }
}
