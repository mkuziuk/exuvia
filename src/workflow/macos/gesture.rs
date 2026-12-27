//! Peekaboo 3.10 takes global points for drag and swipe, even when the
//! command names a window. Exuvia's foreground form accepts local points.

use super::{bridge, desktop_size, target_window};
use crate::{Error, Result, Run, json::parse_ui, workflow::valid_identity};
use clap::Parser;
use serde_json::{Value, json};

#[derive(Parser)]
struct Gesture {
    #[arg(long)]
    app: String,
    #[arg(long)]
    window_title: String,
    #[arg(long)]
    window_id: String,
    #[arg(long)]
    foreground: bool,
    #[arg(long)]
    no_auto_focus: bool,
    #[arg(long)]
    json: bool,
    #[arg(long, value_parser = point)]
    from_coords: [u32; 2],
    #[arg(long, value_parser = point)]
    to_coords: [u32; 2],
    #[arg(long, default_value_t = 500, value_parser = clap::value_parser!(u32).range(1..))]
    duration: u32,
    #[arg(long, default_value_t = 20, value_parser = clap::value_parser!(u32).range(1..=1000))]
    steps: u32,
    #[arg(long, default_value = "linear", value_parser = ["linear"])]
    profile: String,
}

fn point(raw: &str) -> std::result::Result<[u32; 2], &'static str> {
    let bad = "expected a window-relative X,Y pair";
    let (x, y) = raw.split_once(',').ok_or(bad)?;
    Ok([x.parse().map_err(|_| bad)?, y.parse().map_err(|_| bad)?])
}

fn matches_point(value: &Value, [x, y]: [u32; 2]) -> bool {
    value["x"].as_f64() == Some(x.into()) && value["y"].as_f64() == Some(y.into())
}

pub(super) fn dispatch(run: &Run, timeout: u64, args: &[&str]) -> Result<Vec<u8>> {
    let options = Gesture::try_parse_from(args).map_err(|e| Error::usage(e.to_string()))?;
    if u64::from(options.duration) >= timeout.saturating_mul(1000) {
        return Err(Error::usage(
            "gesture duration must fit within the UI timeout",
        ));
    }
    if !options.foreground
        || !options.no_auto_focus
        || !options.json
        || !valid_identity(&options.app)
        || !valid_identity(&options.window_title)
        || options.window_id.is_empty()
        || options.from_coords == options.to_coords
    {
        return Err(Error::usage(
            "expected distinct points, an exact app, title and window ID, --no-auto-focus and --json",
        ));
    }
    let target = || target_window(run, &options.app, &options.window_title, &options.window_id);
    let window = target()?;
    if !window.front {
        return Err(Error::blocked(
            "requested macOS window does not own keyboard focus",
        ));
    }
    let [[x, y], [width, height]] = window
        .bounds
        .ok_or_else(|| Error::blocked("expected window bounds on the guest display"))?;
    let display = desktop_size(run)?
        .ok_or_else(|| Error::blocked("expected the setup desktop before a foreground gesture"))?;
    if u64::from(x) + u64::from(width) > display.0 || u64::from(y) + u64::from(height) > display.1 {
        return Err(Error::blocked(
            "gesture window extends outside the guest display",
        ));
    }
    let screen = |[dx, dy]: [u32; 2]| {
        if dx >= width || dy >= height {
            return Err(Error::usage("gesture point is outside the selected window"));
        }
        Ok([x + dx, y + dy])
    };
    let from = screen(options.from_coords)?;
    let to = screen(options.to_coords)?;
    let start = format!("{},{}", from[0], from[1]);
    let end = format!("{},{}", to[0], to[1]);
    let invoke = |action: &[&str]| {
        let mut command = action.to_vec();
        command.extend([
            "--app",
            &options.app,
            "--window-title",
            &options.window_title,
            "--window-id",
            &options.window_id,
            "--no-auto-focus",
            "--json",
        ]);
        let reply = parse_ui(&bridge(run, timeout, &command)?)?;
        if reply["success"] != true || reply["data"]["success"] != true {
            return Err(Error::blocked("gesture driver did not confirm the command"));
        }
        Ok(reply)
    };
    // Hover may change the window. Recheck the target before button-down
    // and never retry a gesture when its outcome is uncertain.
    let moved = invoke(&["move", "--coords", &start])?;
    if !matches_point(&moved["data"]["targetLocation"], from) || target()? != window {
        return Err(Error::blocked(
            "gesture start or focused window changed before dispatch",
        ));
    }
    let mut reply = invoke(&[
        args[0],
        "--from-coords",
        &start,
        "--to-coords",
        &end,
        "--duration",
        &options.duration.to_string(),
        "--steps",
        &options.steps.to_string(),
        "--profile",
        &options.profile,
    ])?;
    let (a, b) = if args[0] == "drag" {
        ("from", "to")
    } else {
        ("fromLocation", "toLocation")
    };
    if !matches_point(&reply["data"][a], from)
        || !matches_point(&reply["data"][b], to)
        || target()? != window
    {
        return Err(Error::blocked(
            "gesture endpoints or focused window changed during dispatch",
        ));
    }
    // This driver only acknowledges dispatch. The caller must observe the
    // resulting application state before treating delivery as successful.
    reply["exuvia"] = json!({"window_id": window.id, "delivery": "unverified"});
    Ok(serde_json::to_vec(&reply)?)
}
