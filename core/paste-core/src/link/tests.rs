use super::*;
use std::net::{IpAddr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

type Requests = Arc<Mutex<Vec<(Url, Vec<SocketAddr>)>>>;

#[derive(Default)]
struct Fixture {
    addresses: Vec<IpAddr>,
    requests: Requests,
    delay: Duration,
    page_gate: Option<Arc<tokio::sync::Notify>>,
    icon_gate: Option<Arc<tokio::sync::Notify>>,
    responses: Mutex<std::collections::VecDeque<http::Response<Vec<u8>>>>,
}
impl Network for Fixture {
    async fn resolve(&self, _: &str) -> Option<Vec<IpAddr>> {
        Some(self.addresses.clone())
    }
    async fn get(&self, url: Url, peer: Vec<SocketAddr>) -> Option<reqwest::Response> {
        let icon = url.path() == "/favicon.ico";
        self.requests.lock().unwrap().push((url, peer));
        if let Some(gate) = if icon {
            &self.icon_gate
        } else {
            &self.page_gate
        } {
            gate.notified().await;
        }
        tokio::time::sleep(self.delay).await;
        self.responses.lock().unwrap().pop_front().map(Into::into)
    }
}
fn fixture() -> Fixture {
    Fixture {
        addresses: vec!["8.8.4.4".parse().unwrap()],
        ..Default::default()
    }
}
fn response(body: Vec<u8>) -> http::Response<Vec<u8>> {
    http::Response::new(body)
}
fn png(width: u32, height: u32) -> Vec<u8> {
    let mut out = std::io::Cursor::new(Vec::new());
    image::RgbaImage::new(width, height)
        .write_to(&mut out, image::ImageFormat::Png)
        .unwrap();
    out.into_inner()
}

fn url() -> Url {
    Url::parse("https://site.example/article").unwrap()
}

#[tokio::test]
async fn refuses_nonpublic_targets_and_mixed_dns_before_http() {
    let mut net = fixture();
    for host in [
        "localhost",
        "a.localhost.",
        "127.1",
        "10.2.1.1",
        "172.31.255.255",
        "192.168.1.1",
        "169.254.2.1",
        "0.0.0.0",
        "224.1.0.2",
        "255.255.255.255",
        "100.127.255.255",
        "198.18.0.1",
        "192.0.2.1",
        "[::]",
        "[::1]",
        "[fd00::5]",
        "[fe80::2]",
        "[ff02::1]",
        "[::ffff:192.168.0.1]",
        "[2001:db8::1]",
        "[2002::1]",
    ] {
        assert!(
            fetch(&net, Url::parse(&format!("http://{host}/")).unwrap())
                .await
                .is_none(),
            "{host}"
        );
    }
    net.addresses.push("127.0.0.1".parse().unwrap());
    assert!(fetch(&net, url()).await.is_none());
    assert!(
        fetch(&net, Url::parse("ftp://site.example/").unwrap())
            .await
            .is_none()
    );
    assert!(net.requests.lock().unwrap().is_empty());
}

#[tokio::test]
async fn checks_redirect_and_stream_limit() {
    let net = fixture();
    net.responses.lock().unwrap().push_back(
        http::Response::builder()
            .status(302)
            .header("location", "http://127.0.0.1/private")
            .body(vec![])
            .unwrap(),
    );
    assert!(fetch(&net, url()).await.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 1);
    net.responses
        .lock()
        .unwrap()
        .push_back(response(vec![b'x'; 512 * 1024 + 1]));
    assert!(fetch(&net, url()).await.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn parses_final_page_entities_and_rejects_oversize_icon() {
    let net = fixture();
    net.responses.lock().unwrap().extend([
        http::Response::builder().status(301).header("location","/docs/page").body(vec![]).unwrap(),
        response(br#"<meta property="og:title" content="OG"><title> Hello &amp; world </title><link href="icon.png" rel="shortcut icon">"#.to_vec()),
        response(vec![0;128*1024+1])
    ]);
    let result = fetch(&net, url()).await.unwrap();
    assert_eq!(result.title.as_deref(), Some("Hello & world"));
    assert!(result.icon.is_none());
    let requests = net.requests.lock().unwrap();
    assert_eq!(requests[2].0.path(), "/docs/icon.png");
    assert!(
        requests
            .iter()
            .all(|(_, peer)| peer == &["8.8.4.4:443".parse::<SocketAddr>().unwrap()])
    );
}

use crate::{
    CardMetadata, CardSummary, EngineEventListener, IngestResult, ItemUpdateCause, PasteEngine,
    RawClipboardSnapshot, SettingsPatch,
};
use std::sync::mpsc;

struct Events(mpsc::Sender<(CardSummary, ItemUpdateCause)>);
impl EngineEventListener for Events {
    fn on_item_updated(&self, card: CardSummary, cause: ItemUpdateCause) {
        self.0.send((card, cause)).unwrap();
    }
    fn on_history_changed(&self) {}
}

#[test]
fn disabled_then_bumped_persists_icon_before_update_event() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    let gate = Arc::new(tokio::sync::Notify::new());
    net.icon_gate = Some(gate.clone());
    let bytes = png(1, 1);
    net.responses.lock().unwrap().extend([
        response(br#"<meta property="og:title" content="A &amp; B">"#.to_vec()),
        response(bytes.clone()),
    ]);
    let requests = net.requests.clone();
    let (send, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(send))),
        net,
    )
    .unwrap();
    let enabled = |on| {
        engine
            .update_settings(SettingsPatch {
                link_previews: Some(on),
                ..Default::default()
            })
            .unwrap()
    };
    enabled(false);
    let snapshot = RawClipboardSnapshot {
        text: Some(url().to_string()),
        ..Default::default()
    };
    engine.ingest(snapshot.clone()).unwrap();
    assert_eq!(events.try_recv().unwrap().1, ItemUpdateCause::Capture);
    assert!(events.recv_timeout(Duration::from_millis(80)).is_err());
    assert!(requests.lock().unwrap().is_empty());
    enabled(true);
    let IngestResult::Bumped(card) = engine.ingest(snapshot).unwrap() else {
        panic!("expected bump")
    };
    assert_eq!(
        events.try_recv().expect("ingest must emit an item update"),
        (card.clone(), ItemUpdateCause::Capture)
    );
    // The icon is staged while another handle owns SQLite's writer slot. The CAS
    // lease must keep even a concurrent sweep from removing it before commit.
    let hash = blake3::hash(&bytes).to_hex().to_string();
    let blob_path = dir.path().join("blobs").join(&hash[..2]).join(&hash);
    let other = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    other.execute_batch("BEGIN IMMEDIATE").unwrap();
    gate.notify_one();
    let start = std::time::Instant::now();
    while !blob_path.exists() && start.elapsed() < Duration::from_secs(2) {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap().len(), 2);
    assert_eq!(std::fs::read(&blob_path).unwrap(), bytes);
    assert!(events.try_recv().is_err());
    let sweeper = crate::Blobs::open(dir.path()).unwrap();
    let (started, snapshots) = mpsc::channel();
    std::thread::scope(|scope| {
        let path = dir.path();
        let gc = scope.spawn(move || {
            sweeper.sweep(|| {
                started.send(()).unwrap();
                let db = rusqlite::Connection::open(path.join("paste.sqlite3"))?;
                crate::storage::live_blob_hashes(&db)
            })
        });
        let premature_snapshot = snapshots.recv_timeout(Duration::from_millis(100));
        other.execute_batch("COMMIT").unwrap();
        gc.join().unwrap().unwrap();
        assert_eq!(premature_snapshot, Err(mpsc::RecvTimeoutError::Timeout));
        snapshots.recv().unwrap();
    });
    let (update, cause) = events.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(cause, ItemUpdateCause::LinkMetadata);
    assert_eq!(update.id, card.id);
    assert_eq!(update.updated_at, card.updated_at);
    let CardMetadata::Link {
        title,
        favicon_blob_hash,
        ..
    } = &update.metadata
    else {
        panic!()
    };
    assert_eq!(title.as_deref(), Some("A & B"));
    assert_eq!(favicon_blob_hash.as_ref(), Some(&hash));
    assert_eq!(requests.lock().unwrap()[1].0.path(), "/favicon.ico");
    engine.run_maintenance_gc().unwrap();
    assert_eq!(std::fs::read(blob_path).unwrap(), bytes);
    assert_eq!(
        engine.query_cards(Default::default()).unwrap().items,
        vec![update]
    );
}

#[test]
fn clear_revokes_pending_preview_even_when_the_link_survives_in_a_pinboard() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    let gate = Arc::new(tokio::sync::Notify::new());
    net.icon_gate = Some(gate.clone());
    net.responses
        .lock()
        .unwrap()
        .push_back(response(b"<title>late title</title>".to_vec()));
    let requests = net.requests.clone();
    let (sender, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "capture".into(),
        Some(Arc::new(Events(sender))),
        net,
    )
    .unwrap();
    let other = PasteEngine::open(dir.path(), "settings", None).unwrap();
    engine
        .ingest(RawClipboardSnapshot {
            text: Some(url().to_string()),
            ..Default::default()
        })
        .unwrap();
    let (card, cause) = events.recv_timeout(Duration::from_secs(1)).unwrap();
    assert_eq!(cause, ItemUpdateCause::Capture);
    let board = engine
        .create_pinboard_with_item("保留", crate::PinboardColor::Teal, Some(&card.id))
        .unwrap();
    let mut renamed = engine
        .rename_item(&card.id, Some("我的标题".into()))
        .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while requests.lock().unwrap().len() < 2 && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap().len(), 2);
    other.clear_history().unwrap();
    renamed.in_history = false;
    gate.notify_one();
    assert!(events.recv_timeout(Duration::from_millis(150)).is_err());
    let page = engine
        .query_cards(crate::QueryFilter {
            scope: crate::QueryScope::Pinboard { id: board.id },
            ..Default::default()
        })
        .unwrap();
    assert_eq!(page.items, [renamed]);
}

#[test]
fn three_second_deadline_includes_icon_and_ingest_does_not_wait() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    net.delay = Duration::from_millis(1700);
    net.responses
        .lock()
        .unwrap()
        .extend([response(b"<title>Slow</title>".to_vec()), response(vec![])]);
    let requests = net.requests.clone();
    let (send, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(send))),
        net,
    )
    .unwrap();
    let start = std::time::Instant::now();
    engine
        .ingest(RawClipboardSnapshot {
            text: Some(url().to_string()),
            ..Default::default()
        })
        .unwrap();
    events.try_recv().expect("ingest must emit an item update");
    assert!(start.elapsed() < Duration::from_millis(1500));
    assert!(events.recv_timeout(Duration::from_millis(3700)).is_err());
    assert_eq!(requests.lock().unwrap().len(), 2);
}

#[tokio::test]
async fn enforces_limit_across_chunks_without_content_length() {
    for extra in [0, 1] {
        let chunks = [vec![0u8; HTML_LIMIT / 2], vec![1u8; HTML_LIMIT / 2 + extra]];
        let body = reqwest::Body::wrap_stream(futures_util::stream::iter(
            chunks.map(Ok::<_, std::io::Error>),
        ));
        let response = reqwest::Response::from(http::Response::new(body));
        assert_eq!(response.content_length(), None);
        assert_eq!(
            limited_body(response, HTML_LIMIT).await.map(|b| b.len()),
            (extra == 0).then_some(HTML_LIMIT)
        );
    }
}

#[test]
fn disabling_cancels_the_three_active_jobs_and_discards_the_queue() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    // Hold the first three requests until revocation even on slow CI machines.
    let gate = Arc::new(tokio::sync::Notify::new());
    net.page_gate = Some(gate.clone());
    let requests = net.requests.clone();
    let engine = PasteEngine::open_with_network(dir.path(), "test".into(), None, net).unwrap();
    for n in 0..65 {
        engine
            .ingest(RawClipboardSnapshot {
                text: Some(format!("https://site.example/{n}")),
                ..Default::default()
            })
            .unwrap();
    }
    let start = std::time::Instant::now();
    while requests.lock().unwrap().len() < 3 && start.elapsed() < Duration::from_secs(1) {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap().len(), 3);
    engine
        .update_settings(SettingsPatch {
            link_previews: Some(false),
            ..Default::default()
        })
        .unwrap();
    engine
        .update_settings(SettingsPatch {
            link_previews: Some(true),
            ..Default::default()
        })
        .unwrap();
    gate.notify_waiters();
    std::thread::sleep(Duration::from_millis(600));
    assert_eq!(requests.lock().unwrap().len(), 3);
}

#[tokio::test]
async fn bounds_redirect_chain_and_rechecks_favicon_destination() {
    let net = fixture();
    for _ in 0..6 {
        net.responses.lock().unwrap().push_back(
            http::Response::builder()
                .status(302)
                .header("location", "/next")
                .body(vec![])
                .unwrap(),
        );
    }
    assert!(fetch(&net, url()).await.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 6);
    net.responses.lock().unwrap().push_back(response(
        br#"<title>X</title><link rel="apple-touch-icon" href="http://[::1]/icon">"#.to_vec(),
    ));
    assert!(fetch(&net, url()).await.unwrap().icon.is_none());
    assert_eq!(net.requests.lock().unwrap().len(), 8);
    assert_eq!(net.requests.lock().unwrap()[7].0.path(), "/favicon.ico");
}

#[test]
fn another_handle_revokes_inflight_redirects_and_favicons() {
    for first in [
        response(b"<title>Public</title>".to_vec()),
        http::Response::builder()
            .status(302)
            .header("location", "/next")
            .body(vec![])
            .unwrap(),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let alias = dir.path().join("alias");
        std::fs::create_dir(&alias).unwrap();
        let mut net = fixture();
        let gate = Arc::new(tokio::sync::Notify::new());
        net.page_gate = Some(gate.clone());
        net.responses.lock().unwrap().push_back(first);
        let requests = net.requests.clone();
        let engine = PasteEngine::open_with_network(dir.path(), "a".into(), None, net).unwrap();
        let other = PasteEngine::open(alias.join(".."), "b", None).unwrap();
        engine
            .ingest(RawClipboardSnapshot {
                text: Some(url().to_string()),
                ..Default::default()
            })
            .unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(1);
        while requests.lock().unwrap().is_empty() && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(requests.lock().unwrap().len(), 1);
        other
            .update_settings(SettingsPatch {
                link_previews: Some(false),
                ..Default::default()
            })
            .unwrap();
        gate.notify_one();
        std::thread::sleep(Duration::from_millis(120));
        assert_eq!(requests.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn transport_falls_back_and_keeps_host_header() {
    use std::io::{Read, Write};
    let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let address = server.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        let (mut stream, _) = server.accept().unwrap();
        let mut request = [0; 1024];
        let n = stream.read(&mut request).unwrap();
        assert!(
            String::from_utf8_lossy(&request[..n])
                .to_ascii_lowercase()
                .contains("host: site.example:")
        );
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
            .unwrap();
    });
    let first = SocketAddr::new("::1".parse().unwrap(), address.port());
    let url = Url::parse(&format!("http://site.example:{}/", address.port())).unwrap();
    let net = PublicNetwork::default();
    let response = tokio::time::timeout(Duration::from_secs(3), net.get(url, vec![first, address]))
        .await
        .unwrap()
        .unwrap();
    assert_eq!(response.text().await.unwrap(), "ok");
    server.join().unwrap();
}

#[test]
fn resolver_retries_after_failure_and_refreshes_on_change_or_age() {
    let mut cache = ResolverCache::default();
    let start = Instant::now();
    let stamp = Some(std::time::SystemTime::UNIX_EPOCH);
    assert_eq!(cache.get(start, None, || None), None);
    assert_eq!(cache.get(start, None, || Some(1)), Some(1));
    assert_eq!(cache.get(start, None, || Some(2)), Some(1));
    assert_eq!(cache.get(start, stamp, || Some(2)), Some(2));
    assert_eq!(
        cache.get(start + Duration::from_secs(31), stamp, || Some(3)),
        Some(3)
    );
}

#[tokio::test]
async fn explicit_non_html_skips_page_and_icons() {
    for mime in [
        "application/json",
        "application/pdf",
        "application/octet-stream",
        "image/png",
        "text/plain",
    ] {
        let net = fixture();
        net.responses.lock().unwrap().push_back(
            http::Response::builder()
                .header("content-type", mime)
                .body(b"<title>ignored</title>".to_vec())
                .unwrap(),
        );
        assert!(fetch(&net, url()).await.is_none(), "{mime}");
        assert_eq!(net.requests.lock().unwrap().len(), 1);
    }
}

#[tokio::test]
async fn skips_svg_and_undecodable_icons_before_png() {
    let net = fixture();
    let html = br#"<head><meta property="og:title" content="fallback"><title>  A
    B  </title><link rel="icon" href="/typed" type="image/svg+xml"><link rel="icon" href="/icon.SVG?v=1"><link rel="icon" href="/broken"><link rel="icon" href="/good.png"></head>"#;
    let icon = png(1, 1);
    net.responses.lock().unwrap().extend([
        http::Response::builder()
            .header("content-type", "Application/XHTML+XML; charset=utf-8")
            .body(html.to_vec())
            .unwrap(),
        response(b"not an icon".to_vec()),
        response(icon.clone()),
    ]);
    let result = fetch(&net, url()).await.unwrap();
    assert_eq!(result.title.as_deref(), Some("A B"));
    assert_eq!(result.icon, Some(icon));
    assert_eq!(
        net.requests
            .lock()
            .unwrap()
            .iter()
            .map(|(u, _)| u.path())
            .collect::<Vec<_>>(),
        ["/article", "/broken", "/good.png"]
    );
}

struct BlockedRequests {
    started: mpsc::Sender<String>,
    cancelled: mpsc::Sender<()>,
    finish_page: Arc<tokio::sync::Notify>,
}
impl Network for BlockedRequests {
    async fn resolve(&self, _: &str) -> Option<Vec<IpAddr>> {
        Some(vec!["8.8.8.8".parse().unwrap()])
    }
    async fn get(&self, url: Url, _: Vec<SocketAddr>) -> Option<Response> {
        self.started.send(url.path().into()).unwrap();
        match url.path() {
            "/slow" => {
                struct InFlight(mpsc::Sender<()>);
                impl Drop for InFlight {
                    fn drop(&mut self) {
                        let _ = self.0.send(());
                    }
                }
                let _request = InFlight(self.cancelled.clone());
                std::future::pending().await
            }
            "/fast" => {
                self.finish_page.notified().await;
                Some(response(b"<title>fast</title>".to_vec()).into())
            }
            _ => None,
        }
    }
}

#[test]
fn disk_contention_does_not_delay_network_timeout_or_engine_drop() {
    for drop_early in [true, false] {
        let dir = tempfile::tempdir().unwrap();
        let (started, requests) = mpsc::channel();
        let (cancelled, cancellations) = mpsc::channel();
        let gate = Arc::new(tokio::sync::Notify::new());
        let net = BlockedRequests {
            started,
            cancelled,
            finish_page: gate.clone(),
        };
        let engine = PasteEngine::open_with_network(dir.path(), "test".into(), None, net).unwrap();
        for path in ["slow", "fast"] {
            engine
                .ingest(RawClipboardSnapshot {
                    text: Some(format!("https://site.example/{path}")),
                    ..Default::default()
                })
                .unwrap();
            assert_eq!(
                requests.recv_timeout(Duration::from_secs(1)).unwrap(),
                format!("/{path}")
            );
        }
        let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
        db.execute_batch("BEGIN IMMEDIATE").unwrap();
        gate.notify_one();
        assert_eq!(
            requests.recv_timeout(Duration::from_secs(1)).unwrap(),
            "/favicon.ico"
        );
        std::thread::sleep(Duration::from_millis(80));
        if drop_early {
            let (done, dropped) = mpsc::channel();
            let thread = std::thread::spawn(move || {
                drop(engine);
                done.send(()).unwrap();
            });
            let result = dropped.recv_timeout(Duration::from_millis(700));
            db.execute_batch("ROLLBACK").unwrap();
            thread.join().unwrap();
            assert!(result.is_ok(), "engine drop waited for the SQLite writer");
        } else {
            let result = cancellations.recv_timeout(Duration::from_millis(3300));
            db.execute_batch("ROLLBACK").unwrap();
            assert!(
                result.is_ok(),
                "disk contention delayed the three second timeout"
            );
        }
    }
}

#[tokio::test]
async fn each_request_receives_the_whole_validated_address_set() {
    let mut net = fixture();
    net.addresses.push("2606:4700:4700::1111".parse().unwrap());
    net.responses
        .lock()
        .unwrap()
        .push_back(response(b"<title>Dual stack</title>".to_vec()));
    assert!(fetch(&net, url()).await.is_some());
    let expected = [
        "8.8.4.4:443".parse::<SocketAddr>().unwrap(),
        "[2606:4700:4700::1111]:443".parse().unwrap(),
    ];
    let calls = net.requests.lock().unwrap();
    assert_eq!(calls.len(), 2);
    assert!(calls.iter().all(|(_, peers)| peers == &expected));
}

#[tokio::test]
async fn system_resolver_initializes_and_resolves_localhost_without_http() {
    let network = PublicNetwork::default();
    let ips = network.resolve("localhost").await.unwrap();
    assert!(!ips.is_empty());
    assert!(ips.iter().all(IpAddr::is_loopback));
}

#[test]
fn twitter_cover_is_cached_separately_from_the_icon_and_original_url() {
    let dir = tempfile::tempdir().unwrap();
    let net = fixture();
    let requests = net.requests.clone();
    let icon = png(32, 32);
    let html = br#"<title>Awesome Wallpapers - wallhaven.cc</title>
            <meta name="twitter:image" content="/images/layout/twitter-card.jpg">"#;
    net.responses.lock().unwrap().extend([
        response(html.to_vec()),
        response(icon.clone()),
        http::Response::builder().status(503).body(vec![]).unwrap(),
        response(html.to_vec()),
        response(icon.clone()),
        response(png(800, 400)),
    ]);
    let (sender, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(sender))),
        net,
    )
    .unwrap();
    let snapshot = RawClipboardSnapshot {
        text: Some(url().to_string()),
        ..Default::default()
    };
    // A transient cover failure must not mark the page as having no cover.
    engine.ingest(snapshot.clone()).unwrap();
    assert_eq!(events.try_recv().unwrap().1, ItemUpdateCause::Capture);
    let (partial, _) = events.recv_timeout(Duration::from_secs(3)).unwrap();
    assert!(partial.thumbnail_path.is_none());
    assert!(matches!(
        partial.metadata,
        CardMetadata::Link {
            title: Some(_),
            favicon_blob_hash: Some(_),
            ..
        }
    ));
    engine.ingest(snapshot.clone()).unwrap();
    let (initial, _) = events.try_recv().unwrap();
    let (card, cause) = events.recv_timeout(Duration::from_secs(3)).unwrap();
    assert_eq!(cause, ItemUpdateCause::LinkMetadata);
    assert_eq!(card.updated_at, initial.updated_at);
    assert_eq!(card.id, initial.id);
    assert_eq!(
        requests.lock().unwrap()[2].0.path(),
        "/images/layout/twitter-card.jpg"
    );
    let crate::ItemDetail::Link {
        url: stored,
        favicon_blob_hash,
        ..
    } = engine.load_item_detail(&card.id).unwrap()
    else {
        panic!()
    };
    assert_eq!(stored, url().as_str());
    assert_eq!(
        favicon_blob_hash.unwrap(),
        blake3::hash(&icon).to_hex().to_string()
    );
    let thumb = card.thumbnail_path.unwrap();
    engine.run_maintenance_gc().unwrap();
    let decoded = image::load_from_memory(&std::fs::read(&thumb).unwrap()).unwrap();
    assert_eq!((decoded.width(), decoded.height()), (640, 320));
    let IngestResult::Bumped(bumped) = engine.ingest(snapshot).unwrap() else {
        panic!()
    };
    assert_eq!(bumped.thumbnail_path.as_ref(), Some(&thumb));
    engine.clear_history().unwrap();
    assert!(!thumb.exists());
}

#[tokio::test]
async fn open_graph_takes_priority_and_invalid_covers_keep_the_title_and_icon() {
    for cover in [
        response(vec![0; COVER_LIMIT + 1]),
        http::Response::builder()
            .status(302)
            .header("location", "http://127.0.0.1/private")
            .body(vec![])
            .unwrap(),
    ] {
        let net = fixture();
        let icon = png(16, 16);
        net.responses.lock().unwrap().extend([
            response(
                br#"<title>Title</title><meta name="twitter:image" content="other.png">
                <meta property="og:image" content="//cdn.example/cover.png">"#
                    .to_vec(),
            ),
            response(icon.clone()),
            cover,
        ]);
        let result = fetch(&net, url()).await.unwrap();
        assert_eq!(result.title.as_deref(), Some("Title"));
        assert_eq!(result.icon, Some(icon));
        assert!(result.cover.is_none());
        let requests = net.requests.lock().unwrap();
        assert_eq!(requests.len(), 3);
        assert_eq!(requests[2].0.as_str(), "https://cdn.example/cover.png");
    }
    assert!(cover_thumbnail(b"invalid").is_none());
    assert!(cover_thumbnail(&png(1, 1)).is_none());
    assert!(cover_thumbnail(&png(4097, 80)).is_none());
}

fn cover_size(path: &std::path::Path) -> (u32, u32) {
    let decoded = image::load_from_memory(&std::fs::read(path).unwrap()).unwrap();
    (decoded.width(), decoded.height())
}

#[test]
fn edit_link_requeues_and_rejects_the_old_page_even_across_handles() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    let gate = Arc::new(tokio::sync::Notify::new());
    net.icon_gate = Some(gate.clone());
    net.responses.lock().unwrap().extend([
        response(br#"<title>stale</title><meta property="og:image" content="/old.png">"#.to_vec()),
        response(png(18, 18)),
        response(png(320, 160)),
    ]);
    let requests = net.requests.clone();
    let (sender, events) = mpsc::channel();
    let listener = Arc::new(Events(sender));
    let a = PasteEngine::open_with_network(dir.path(), "a".into(), Some(listener.clone()), net)
        .unwrap();
    let fresh = fixture();
    fresh.responses.lock().unwrap().extend([
        response(br#"<title>fresh</title><meta property="og:image" content="/new.png">"#.to_vec()),
        response(png(32, 32)),
        response(png(240, 120)),
    ]);
    let fresh_requests = fresh.requests.clone();
    let b = PasteEngine::open_with_network(dir.path(), "b".into(), Some(listener), fresh).unwrap();
    a.ingest(RawClipboardSnapshot {
        text: Some(url().to_string()),
        ..Default::default()
    })
    .unwrap();
    let (card, _) = events.recv_timeout(Duration::from_secs(1)).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while requests.lock().unwrap().len() < 2 && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap().len(), 2);
    let draft = b.load_editable(&card.id).unwrap();
    b.edit_item(&draft.version, "https://site.example/edited", None)
        .unwrap();
    let (update, cause) = events.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(cause, ItemUpdateCause::LinkMetadata);
    assert!(matches!(&update.metadata, CardMetadata::Link {title: Some(t), ..} if t == "fresh"));
    assert_eq!(fresh_requests.lock().unwrap()[0].0.path(), "/edited");
    let thumb = update.thumbnail_path.as_ref().unwrap();
    assert_eq!(cover_size(thumb), (240, 120));
    gate.notify_one();
    assert!(events.recv_timeout(Duration::from_millis(200)).is_err());
    assert_eq!(requests.lock().unwrap().len(), 3);
    assert_eq!(a.query_cards(Default::default()).unwrap().items, [update]);
    assert_eq!(
        a.query_cards(crate::QueryFilter {
            query: Some("/edited".into()),
            ..Default::default()
        })
        .unwrap()
        .items
        .len(),
        1
    );
}

#[test]
fn edit_preview_opt_out_in_another_process_prevents_icon_publication() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    let gate = Arc::new(tokio::sync::Notify::new());
    net.icon_gate = Some(gate.clone());
    net.responses.lock().unwrap().extend([
        response(b"<title>blocked</title>".to_vec()),
        response(png(1, 1)),
    ]);
    let requests = net.requests.clone();
    let (sender, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(sender))),
        net,
    )
    .unwrap();
    engine
        .ingest(RawClipboardSnapshot {
            text: Some(url().to_string()),
            ..Default::default()
        })
        .unwrap();
    let (card, _) = events.recv_timeout(Duration::from_secs(1)).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while requests.lock().unwrap().len() < 2 && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap().len(), 2);
    // External settings writes cannot signal this process's in-memory cancellation channel.
    let db = rusqlite::Connection::open(dir.path().join("paste.sqlite3")).unwrap();
    db.execute(
        "UPDATE config SET settings=json_set(settings,'$.link_previews',json('false'))",
        [],
    )
    .unwrap();
    gate.notify_one();
    assert!(events.recv_timeout(Duration::from_millis(200)).is_err());
    assert_eq!(
        engine.query_cards(Default::default()).unwrap().items,
        [card]
    );
    assert_eq!(
        std::fs::read_dir(dir.path().join("blobs")).unwrap().count(),
        0
    );
}

#[test]
fn edit_link_releases_cover_icon_and_title_together_before_refetch() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    let gate = Arc::new(tokio::sync::Notify::new());
    net.icon_gate = Some(gate.clone());
    net.responses.lock().unwrap().extend([
        response(
            br#"<title>oldtitle</title><meta property="og:image" content="/old.png">"#.to_vec(),
        ),
        response(png(16, 16)),
        response(png(320, 160)),
        response(
            br#"<title>newtitle</title><meta property="og:image" content="/new.png">"#.to_vec(),
        ),
        response(png(32, 32)),
        response(png(240, 120)),
    ]);
    let (sender, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(sender))),
        net,
    )
    .unwrap();
    gate.notify_one();
    engine
        .ingest(RawClipboardSnapshot {
            text: Some(url().to_string()),
            ..Default::default()
        })
        .unwrap();
    let (initial, _) = events.recv_timeout(Duration::from_secs(1)).unwrap();
    let (enriched, _) = events.recv_timeout(Duration::from_secs(3)).unwrap();
    let old = enriched.thumbnail_path.unwrap();
    assert!(old.exists());
    let draft = engine.load_editable(&initial.id).unwrap();
    let saved = engine
        .edit_item(&draft.version, "https://site.example/replaced", None)
        .unwrap();
    assert_eq!(saved.id, initial.id);
    assert!(saved.thumbnail_path.is_none());
    assert!(matches!(
        saved.metadata,
        CardMetadata::Link {
            title: None,
            favicon_blob_hash: None,
            ..
        }
    ));
    assert_eq!(
        engine.query_cards(Default::default()).unwrap().items,
        std::slice::from_ref(&saved)
    );
    let search = |q: &str| {
        engine
            .query_cards(crate::QueryFilter {
                query: Some(q.into()),
                ..Default::default()
            })
            .unwrap()
            .items
    };
    assert!(search("oldtitle").is_empty());
    assert!(search("article").is_empty());
    assert_eq!(search("replaced"), [saved]);
    engine.run_maintenance_gc().unwrap();
    assert!(!old.exists());
    gate.notify_one();
    let (fresh, cause) = events.recv_timeout(Duration::from_secs(3)).unwrap();
    assert_eq!(cause, ItemUpdateCause::LinkMetadata);
    assert_eq!(fresh.id, initial.id);
    assert_eq!(
        cover_size(fresh.thumbnail_path.as_ref().unwrap()),
        (240, 120)
    );
    assert!(
        matches!(&fresh.metadata, CardMetadata::Link { title: Some(t), favicon_blob_hash: Some(icon), .. }
        if t == "newtitle" && icon == &blake3::hash(&png(32, 32)).to_hex().to_string())
    );
    assert_eq!(search("newtitle"), [fresh]);
}

#[test]
fn edit_clear_cancels_inflight_cover_for_a_retained_link() {
    let dir = tempfile::tempdir().unwrap();
    let mut net = fixture();
    let gate = Arc::new(tokio::sync::Notify::new());
    net.page_gate = Some(gate.clone());
    net.responses.lock().unwrap().extend([
        response(br#"<title>late</title><meta property="og:image" content="/cover.png">"#.to_vec()),
        response(png(32, 32)),
        response(png(320, 160)),
    ]);
    let requests = net.requests.clone();
    let (sender, events) = mpsc::channel();
    let engine = PasteEngine::open_with_network(
        dir.path(),
        "test".into(),
        Some(Arc::new(Events(sender))),
        net,
    )
    .unwrap();
    let previews = |on| {
        engine
            .update_settings(SettingsPatch {
                link_previews: Some(on),
                ..Default::default()
            })
            .unwrap()
    };
    previews(false);
    engine
        .ingest(RawClipboardSnapshot {
            text: Some(url().to_string()),
            ..Default::default()
        })
        .unwrap();
    let (initial, _) = events.recv_timeout(Duration::from_secs(1)).unwrap();
    let board = engine
        .create_pinboard_with_item("保留", crate::PinboardColor::Teal, Some(&initial.id))
        .unwrap();
    previews(true);
    gate.notify_one();
    let draft = engine.load_editable(&initial.id).unwrap();
    let mut saved = engine
        .edit_item(&draft.version, "https://site.example/changed", None)
        .unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while requests.lock().unwrap().len() < 3 && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert_eq!(requests.lock().unwrap()[2].0.path(), "/cover.png");
    PasteEngine::open(dir.path(), "clear", None)
        .unwrap()
        .clear_history()
        .unwrap();
    gate.notify_one();
    assert!(events.recv_timeout(Duration::from_millis(200)).is_err());
    saved.in_history = false;
    assert_eq!(
        engine
            .query_cards(crate::QueryFilter {
                scope: crate::QueryScope::Pinboard { id: board.id },
                ..Default::default()
            })
            .unwrap()
            .items,
        [saved]
    );
    assert_eq!(
        std::fs::read_dir(dir.path().join("blobs")).unwrap().count(),
        0
    );
}
