//! Translate WinApp 0.5 output without losing the driver's raw window tree.
use crate::{Error, Result, Run};
use serde_json::{Value, json};
use uuid::Uuid;

/// Windows PowerShell sometimes serializes a root array as {value, Count}.
/// An inconsistent count cannot establish how many windows were observed.
pub(super) fn unwrap_output(mut output: Value) -> Result<Value> {
    if output.get("value").is_some() && output.get("Count").is_some() {
        let count = output["Count"]
            .as_u64()
            .ok_or_else(|| Error::blocked("invalid WinApp Count"))?;
        let value = output["value"].take();
        if value.as_array().map_or(1, Vec::len) as u64 != count {
            return Err(Error::blocked("inconsistent WinApp value wrapper"));
        }
        Ok(value)
    } else {
        Ok(output)
    }
}

fn bounds(element: &Value) -> Value {
    // WinApp reports all three shapes, sometimes within the same tree.
    let rect = ["boundingRectangle", "bounds"]
        .iter()
        .find_map(|&key| element.get(key).filter(|v| !v.is_null()))
        .unwrap_or(element);
    let at = |field: &str| rect[field].as_f64().unwrap_or_default();
    let number = |name: &str, fallback: f64| {
        if rect[name].is_null() {
            fallback
        } else {
            at(name)
        }
    };
    json!({
        "x": number("x",at("left")), "y":number("y",at("top")),
        "width":number("width", at("right") - at("left")),
        "height":number("height",at("bottom") - at("top"))
    })
}

fn flatten(nodes: &Value, window: &Value, controls: &mut Vec<Value>) {
    // Real UIA trees can contain bare strings in both elements and children.
    let Some(nodes) = nodes.as_array() else {
        return;
    };
    for element in nodes.iter().filter(|v| v.is_object()) {
        let selector = element["selector"].as_str().unwrap_or_default();
        let automation = element["automationId"].as_str().unwrap_or_default();
        let role =
            if element["isPassword"] == true && !automation.is_empty() && selector == automation {
                "secure text field".to_owned()
            } else {
                // This role authorizes a credential operation. An arbitrary UIA
                // control-type label must never be able to assert that proof.
                element["controlType"]
                    .as_str()
                    .or_else(|| element["type"].as_str())
                    .filter(|s| !s.eq_ignore_ascii_case("secure text field"))
                    .unwrap_or("unknown")
                    .to_ascii_lowercase()
            };
        let rect = bounds(element);
        let actionable = !selector.is_empty()
            && matches!(element["isEnabled"], Value::Null | Value::Bool(true))
            && matches!(element["isOffscreen"], Value::Null | Value::Bool(false))
            && rect["width"].as_f64().is_some_and(|n| n > 0.0)
            && rect["height"].as_f64().is_some_and(|n| n > 0.0);
        let mut control = json!({
            "id":selector, "selector":selector, "automation_id":automation,
            "name":element["name"].as_str().unwrap_or_default(),
            "role_description":role,"is_actionable":actionable,
            "bounds":rect,"window_hwnd":window["hwnd"],"window_title":window["title"]
        });
        // The complete tree lives in data.windows. Copying all descendants
        // into each ancestor's flat entry can make one deep window quadratic.
        control["raw"] = match element {
            Value::Object(props) if element["children"].is_array() => Value::Object(
                props
                    .iter()
                    .filter(|(k, _)| *k != "children")
                    .map(|(k, v)| (k.clone(), v.clone()))
                    .collect(),
            ),
            _ => element.clone(),
        };
        controls.push(control);
        flatten(&element["children"], window, controls);
    }
}

pub fn normalize(run: &Run, command: &str, mut raw: Value, success: bool) -> Result<Value> {
    let mut response = json!({"success":success,"platform":"windows","command":command});
    let typed = matches!(command, "set-value" | "send-keys" | "type");
    if !success {
        // WinApp errors may echo their input. Never publish those for typing.
        response["error"] = if !typed && !raw["error"].is_null() {
            raw["error"].clone()
        } else {
            json!({"code":"winapp_failed","message":"WinApp command failed"})
        };
    }
    let snapshot = || format!("windows-{}-{}", run.id, Uuid::new_v4().simple());
    if typed {
        raw = json!({"value_omitted":true});
    } else if success && matches!(command, "inspect" | "see") {
        let windows = raw["windows"]
            .as_array()
            .ok_or_else(|| Error::blocked("expected WinApp inspect windows"))?;
        let mut controls = Vec::new();
        for window in windows {
            flatten(&window["elements"], window, &mut controls);
        }
        raw["window_title"] = match windows.as_slice() {
            [window] => window["title"].clone(),
            _ => json!(""),
        };
        raw["snapshot_id"] = json!(snapshot());
        raw["ui_elements"] = Value::Array(controls);
    } else if success && command == "list-windows" {
        if !raw.is_array() {
            return Err(Error::blocked("expected a WinApp window list"));
        }
        raw = json!({"snapshot_id":snapshot(),"windows":raw});
    }
    response["data"] = raw;
    Ok(response)
}
