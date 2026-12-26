//! Dismiss only the two notices baked into a fresh Tahoe desktop. Never
//! silence future notifications or act on a banner during an application test.
use super::{Checkpoint, Snapshot, dialog_target, saved_ui, send_ui, system_app, unique};
use crate::{Error, Result, Run};
use serde_json::Value;

const CENTER: &str = "Notification Center";
const NOTICES: [(&str, &str); 2] = [
    (
        "tips",
        "Tips, See what’s new in macOS Tahoe, Discover more ways to personalize with the new design, work across devices, and boost productivity on Mac.",
    ),
    (
        "login",
        "Login Items, App Background Activity, “open” can run in the background. You can manage background activity in Login Items & Extensions.",
    ),
];

fn notification_pid(apps: &Value) -> Option<u64> {
    let center = system_app(
        apps,
        "com.apple.notificationcenterui",
        "/System/Library/CoreServices/NotificationCenter.app",
        "accessory",
    )?;
    center["windowCount"].as_u64().filter(|&n| n > 0)?;
    center["processIdentifier"].as_u64().filter(|&pid| pid > 0)
}

fn overlay(reply: &Value) -> Option<u64> {
    if reply["success"] != true {
        return None;
    }
    let windows = reply["data"]["windows"].as_array()?;
    let window = unique(windows.iter().filter(|w| {
        w["title"] == CENTER && w["subrole"] == "AXSystemDialog" && w["isOnScreen"] == true
    }))?;
    window["window_id"].as_u64().filter(|&id| id > 0)
}

enum Target<'a> {
    Hover(&'a str, &'a str),
    Close(&'a str, &'a str),
}

fn notice<'a>(data: &'a Snapshot, window: u64, description: &str) -> Option<Target<'a>> {
    if data.id().as_u64() != Some(window) || data.window_title.as_deref() != Some(CENTER) {
        return None;
    }
    let group = unique(
        data.ui_elements
            .iter()
            .filter(|e| e["role"] == "group" && e["description"] == description),
    )?;
    let (snapshot, id) = dialog_target(data, CENTER, group)?;
    Some(match close_button(data, group) {
        Some((snapshot, button)) => Target::Close(snapshot, button),
        None => Target::Hover(snapshot, id),
    })
}

// Hovering reveals an xmark and can renumber all subsequent elements. Only
// use the new snapshot, and require the xmark to belong to the same group.
fn close_button<'a>(data: &'a Snapshot, group: &Value) -> Option<(&'a str, &'a str)> {
    let button =
        unique(data.ui_elements.iter().filter(|e| {
            e["role"] == "button" && e["label"] == "Close" && e["identifier"] == "xmark"
        }))?;
    let origin = |e: &Value| Some((e["bounds"]["x"].as_u64()?, e["bounds"]["y"].as_u64()?));
    let point = origin(button)?;
    if point != origin(group)?
        || data.ui_elements.iter().any(|e| {
            e["role"] == "group"
                && e["description"].is_string()
                && e["id"] != group["id"]
                && origin(e) == Some(point)
        })
    {
        return None;
    }
    dialog_target(data, CENTER, button)
}

pub(super) fn dismiss(run: &Run, apps: &Value, timeout: u64) -> Result<()> {
    let Some(pid) = notification_pid(apps) else {
        return Ok(());
    };
    let pid = pid.to_string();
    let visible_overlay = |file: &str| -> Result<_> {
        let list = send_ui(
            run,
            timeout,
            &["list", "windows", "--pid", &pid, "--json"],
            Some(file),
        )?;
        Ok(overlay(&crate::json::parse_ui(&list.bytes)?))
    };
    let Some(window) = visible_overlay("setup-notifications.json")? else {
        return Ok(());
    };
    let capture = |name: &str| {
        Checkpoint::new(run, name)?.capture(&["--pid", &pid, "--window-id", &window.to_string()])
    };
    // On Tahoe the PNG can show the new layout before the AX tree does.
    // Refresh only the observation. Never replay a move or click.
    let refresh = |name: &str, ready: &dyn Fn(&Snapshot) -> bool| -> Result<_> {
        for sample in 1..=4 {
            let screen = capture(&format!("setup-{name}-{sample}"))?;
            if ready(&screen) {
                return Ok(Some(screen));
            }
        }
        Ok(None)
    };
    let mut screen = capture("setup-banners")?;
    for (index, (key, text)) in NOTICES.into_iter().enumerate() {
        let act = |action: &str, suffix: &str, snapshot: &str, id: &str| {
            saved_ui(
                run,
                &format!("setup-{key}-{suffix}"),
                timeout,
                &[action, "--on", id, "--snapshot", snapshot, "--json"],
            )
        };
        let (snapshot, id) = match notice(&screen, window, text) {
            None => continue,
            Some(Target::Close(snapshot, id)) => (snapshot, id),
            Some(Target::Hover(snapshot, id)) => {
                if !act("move", "move", snapshot, id)?.success {
                    continue;
                }
                let Some(hover) = refresh(&format!("{key}-hover"), &|s| {
                    matches!(notice(s, window, text), Some(Target::Close(..)))
                })?
                else {
                    break;
                };
                screen = hover;
                let Some(Target::Close(snapshot, id)) = notice(&screen, window, text) else {
                    break;
                };
                (snapshot, id)
            }
        };
        let click = act("click", "close", snapshot, id)?;
        let point = &click.data["targetPoint"];
        if !click.success
            || click.data["targetApp"] != CENTER
            || point["snapshotId"] != snapshot
            || point["elementId"] != id
        {
            return Err(Error::blocked(
                "could not confirm the guest notification Close action",
            ));
        }
        // The overlay loses its dialog role when the last banner fades.
        // Check the window list without capturing a disappearing window.
        if !NOTICES[index + 1..]
            .iter()
            .any(|(_, other)| notice(&screen, window, other).is_some())
        {
            for sample in 1..=6 {
                if visible_overlay(&format!("setup-notifications-{sample}.json"))? != Some(window) {
                    break;
                }
            }
            break;
        }
        let Some(after) = refresh(&format!("{key}-after"), &|s| {
            !s.ui_elements.iter().any(|e| e["description"] == text)
        })?
        else {
            break;
        };
        screen = after;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn widgets_and_ambiguous_overlays_are_never_targets() {
        let dialog =
            json!({"title":CENTER, "subrole":"AXSystemDialog", "window_id":13, "isOnScreen":true});
        let widget =
            json!({"title":"Month", "subrole":"AXUnknown", "window_id":14, "isOnScreen":true});
        let list = |windows: Value| json!({"success":true,"data":{"windows":windows}});
        assert_eq!(overlay(&list(json!([widget, dialog]))), Some(13));
        assert_eq!(overlay(&list(json!([widget]))), None);
        assert_eq!(overlay(&list(json!([dialog, dialog]))), None);
    }

    #[test]
    fn close_requires_the_exact_banner_and_its_own_fresh_button() {
        let dialog = json!({
            "snapshot_id":"1234-56", "application_name":CENTER, "is_dialog":true,
            "window_title":CENTER, "observation":{"target":{"window_id":13}},
            "ui_elements":[
                {"role":"group","id":"elem_5","description":NOTICES[1].1,"is_actionable":true,"bounds":{"x":80,"y":44}},
                {"role":"button","id":"elem_8","label":"Close","identifier":"xmark","is_actionable":true,"bounds":{"x":80,"y":44}}
            ]
        });
        let target = |value| {
            let data: Snapshot = serde_json::from_value(value).unwrap();
            match notice(&data, 13, NOTICES[1].1) {
                Some(Target::Close(_, id)) => Some(id.to_owned()),
                _ => None,
            }
        };
        assert_eq!(target(dialog.clone()).as_deref(), Some("elem_8"));
        for (path, value) in [
            ("/application_name", json!("UserNotificationCenter")),
            ("/observation/target/window_id", json!(15)),
            (
                "/ui_elements/0/description",
                json!(NOTICES[1].1.replace("“open”", "“Other”")),
            ),
            ("/ui_elements/1/bounds/y", json!(139)),
            ("/ui_elements/1/identifier", json!("other")),
            ("/ui_elements/1/label", json!("Open")),
            ("/ui_elements/1/is_actionable", json!(false)),
            ("/ui_elements/1/id", json!("elem_5")),
        ] {
            let mut other = dialog.clone();
            *other.pointer_mut(path).unwrap() = value;
            assert_eq!(target(other), None, "{path}");
        }
        for element in dialog["ui_elements"].as_array().unwrap() {
            let mut duplicate = dialog.clone();
            duplicate["ui_elements"]
                .as_array_mut()
                .unwrap()
                .push(element.clone());
            assert_eq!(target(duplicate), None);
        }
        let mut overlap = dialog;
        overlap["ui_elements"].as_array_mut().unwrap().push(json!({
            "id":"elem_9", "role":"group", "description":"Unrelated", "bounds":{"x":80,"y":44}
        }));
        assert_eq!(target(overlap), None);
    }

    #[test]
    fn only_a_single_apple_notification_center_can_own_the_login_banners() {
        let center = json!({
            "bundleIdentifier":"com.apple.notificationcenterui",
            "bundlePath":"/System/Library/CoreServices/NotificationCenter.app",
            "processIdentifier":445, "activationPolicy":"accessory", "windowCount":4
        });
        let apps = json!({"success":true,"data":{"applications":[center]}});
        assert_eq!(notification_pid(&apps), Some(445));
        for (field, value) in [
            (
                "bundleIdentifier",
                json!("com.apple.UserNotificationCenter"),
            ),
            ("bundlePath", json!("/tmp/NotificationCenter.app")),
            ("activationPolicy", json!("regular")),
            ("processIdentifier", json!(0)),
            ("windowCount", json!(0)),
        ] {
            let mut other = apps.clone();
            other["data"]["applications"][0][field] = value;
            assert_eq!(notification_pid(&other), None);
        }
        let duplicate = json!({"success":true,"data":{"applications":[center,center]}});
        assert_eq!(notification_pid(&duplicate), None);
    }
}
