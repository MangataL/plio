use super::*;
use serde_json::Value;

fn send(bridge: &Bridge, cmd: Value, bytes: &[u8]) -> Value {
    serde_json::from_str(&bridge.call(cmd.to_string().as_bytes(), bytes).unwrap()).unwrap()
}

#[test]
fn rich_capture_and_generation_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let bridge = Bridge::open(dir.path().to_str().unwrap()).unwrap();
    let command = json!({"op":"capture", "generation":0, "source_app_id":"sample.exe",
        "source_app_name":"来源", "text":"中文\u{0}🌈", "rich_format":"rtf"});
    let rtf = b"{\\rtf1\\ansi\\b example}\0";
    let first = send(&bridge, command.clone(), rtf);
    let id = &first["card"]["id"];
    assert!(id.is_string());
    assert_eq!(&send(&bridge, command.clone(), rtf)["card"]["id"], id);
    let plain = send(
        &bridge,
        json!({"op":"detail","id":id,"omit_rich":true}),
        &[],
    );
    assert_eq!(plain["text"], command["text"]);
    assert!(plain["rich"].is_null() && plain["rich_format"].is_null());
    let detail = send(&bridge, json!({"op":"detail","id":id}), &[]);
    assert_eq!(detail["rich"], STANDARD.encode(rtf));
    assert_eq!(detail["text"], command["text"]);
    assert_eq!(
        send(&bridge, json!({"op":"clear"}), &[])["clear_generation"],
        1
    );
    assert!(send(&bridge, command, rtf)["ignored"].is_string());
    assert_eq!(send(&bridge, json!({"op":"stats"}), &[])["item_count"], 0);
}

#[test]
fn edits_round_trip_rtf_and_reject_stale_drafts_without_reordering() {
    let dir = tempfile::tempdir().unwrap();
    let bridge = Bridge::open(dir.path().to_str().unwrap()).unwrap();
    let capture = |text: &str| {
        send(
            &bridge,
            json!({"op":"capture","generation":0,"source_app_id":"demo","source_app_name":"示例","text":text}),
            &[],
        )["card"].clone()
    };
    let first = capture("before");
    let second = capture("later");
    let id = &first["id"];
    let load = || send(&bridge, json!({"op":"editable","id":id}), &[]);
    let draft = load();
    let change = json!({"op":"edit","version":draft["version"],"text":"after"});
    let rtf = br"{\rtf1\b after}";
    let saved = send(&bridge, change.clone(), rtf);
    assert_eq!(&saved["id"], id);
    assert_eq!(saved["updated_at"], first["updated_at"]);
    assert_eq!(saved["content_revision"], 1);
    let updated = load();
    assert_eq!(updated["detail"]["text"], "after");
    assert_eq!(updated["detail"]["rich"], STANDARD.encode(rtf));
    assert!(matches!(
        bridge.call(change.to_string().as_bytes(), &[]),
        Err(PasteError::EditConflict)
    ));
    assert_eq!(
        send(&bridge, json!({"op":"query","filter":{}}), &[])["items"][0]["id"],
        second["id"]
    );
}

#[test]
fn keep_panel_open_after_adding_to_stack_is_opt_in_and_persistent() {
    let dir = tempfile::tempdir().unwrap();
    let open = || Bridge::open(dir.path().to_str().unwrap()).unwrap();
    let key = "keep_panel_open_after_adding_to_stack";
    let set = |patch| send(&open(), json!({"op":"settings","patch":patch}), &[]);
    assert_eq!(set(json!({}))[key], false);
    assert_eq!(set(json!({(key): true}))[key], true);
    assert_eq!(set(json!({"sound_enabled":true}))[key], true);
    assert_eq!(set(json!({(key): false}))[key], false);
}

#[test]
fn omitted_and_reset_shortcuts_are_distinct() {
    let dir = tempfile::tempdir().unwrap();
    let bridge = Bridge::open(dir.path().to_str().unwrap()).unwrap();
    let set = |patch| send(&bridge, json!({"op":"settings","patch":patch}), &[]);
    let _ = set(json!({"shortcut":"Ctrl+Alt+Y","stack_shortcut":"Ctrl+Alt+Z"}));
    assert_eq!(set(json!({"sound_enabled":true}))["shortcut"], "Ctrl+Alt+Y");
    let state = set(json!({"shortcut":null}));
    assert!(state["shortcut"].is_null());
    assert_eq!(state["stack_shortcut"], "Ctrl+Alt+Z");
    assert_eq!(state["sound_enabled"], true);
}

#[test]
fn grouped_page_cursor_and_atomic_removal() {
    let dir = tempfile::tempdir().unwrap();
    let bridge = Bridge::open(dir.path().to_str().unwrap()).unwrap();
    let send = |cmd| send(&bridge, cmd, &[]);
    let ids: Vec<_> = ["a", "b"]
        .map(|s| {
            send(json!({"op":"capture","generation":0,
        "source_app_id":"test","source_app_name":"Test","text":s}))["card"]["id"]
                .clone()
        })
        .into();
    let board = send(json!({"op":"create_board","name":"工作","color":"blue","ids":ids}));
    let mut query =
        json!({"op":"query","filter":{"limit":1,"scope":{"kind":"pinboard","id":board["id"]}}});
    let first = send(query.clone());
    assert_eq!(first["items"][0]["id"], ids[0]);
    query["filter"]["cursor"] = first["next_cursor"].clone();
    assert_eq!(send(query)["items"][0]["id"], ids[1]);
    assert_eq!(
        send(json!({"op":"delete_board","confirmed":false,"id":board["id"]})),
        false
    );
    send(
        json!({"op":"batch","ids":ids,"change":{"action":"remove_from_history","require_retained":ids}}),
    );
    assert_eq!(send(json!({"op":"query","filter":{}}))["items"], json!([]));
    assert_eq!(
        send(json!({"op":"live","ids":ids}))
            .as_array()
            .unwrap()
            .len(),
        2
    );
    send(json!({"op":"delete_board","confirmed":true,"id":board["id"]}));
    assert_eq!(send(json!({"op":"live","ids":ids})), json!([]));
}

#[test]
fn single_file_image_survives_deletion_without_pairing_a_batch() {
    let dir = tempfile::tempdir().unwrap();
    let bridge = Bridge::open(dir.path().to_str().unwrap()).unwrap();
    let png = STANDARD.decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4b84EAANxATmj6axwAAAAAElFTkSuQmCC").unwrap();
    let path = dir.path().join("企业微信.png");
    std::fs::write(&path, &png).unwrap();
    let mut cmd = json!({"op":"capture","generation":0,"source_app_id":"WXWork.exe",
        "source_app_name":"企业微信","files":[path]});
    let saved = send(&bridge, cmd.clone(), &png);
    let id = &saved["card"]["id"];
    assert_eq!(saved["card"]["kind"], "files");
    assert_eq!(
        saved["card"]["byte_size"],
        path.to_str().unwrap().len() + png.len()
    );
    let load = |id: &Value| send(&bridge, json!({"op":"detail","id":id}), &[]);
    assert_eq!(load(id)["files"][0]["exists"], true);
    std::fs::remove_file(&path).unwrap();
    let file = &load(id)["files"][0];
    assert_eq!(file["path"], json!(path));
    assert_eq!(file["exists"], false);
    let image = &file["image"];
    assert_eq!(image["format"], "png");
    assert_eq!(image["offset"], 0);
    assert_eq!(image["length"], png.len());
    assert_eq!(
        std::fs::read(image["blob_path"].as_str().unwrap()).unwrap(),
        png
    );

    let invalid = send(&bridge, cmd.clone(), b"not an image");
    assert_ne!(invalid["card"]["id"], *id);
    assert!(load(&invalid["card"]["id"])["files"][0]["image"].is_null());
    cmd["files"] = json!([path, dir.path().join("second.png")]);
    let batch = send(&bridge, cmd, &png);
    let files = load(&batch["card"]["id"])["files"]
        .as_array()
        .unwrap()
        .clone();
    assert_eq!(files.len(), 2);
    assert!(files.iter().all(|f| f["image"].is_null()));
}
