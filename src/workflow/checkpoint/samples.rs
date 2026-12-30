//! Advisory comparison of the two views already captured by observe.
//! Keep just a grid of RGB samples while validating each PNG row.

use serde_json::Value;

const COLS: usize = 64;
const ROWS: usize = 48;
type Color = [u8; 3];

#[derive(Clone, Copy)]
pub(super) enum Area {
    Window,
    Desktop([[u32; 2]; 2]),
}

impl Area {
    pub(super) fn desktop(bounds: &Value) -> Option<Self> {
        serde::Deserialize::deserialize(bounds)
            .ok()
            .map(Self::Desktop)
    }
}

pub(super) struct Samples {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    colors: Vec<Color>,
}

impl Samples {
    pub(super) fn new(area: Area, info: &png::Info<'_>) -> Option<Self> {
        // Interlaced rows are not in screen order. A region crossing the
        // display edge cannot be compared to an unclipped window image.
        let [[x, y], [width, height]] = match area {
            Area::Window => [[0, 0], [info.width, info.height]],
            Area::Desktop(bounds) => bounds,
        };
        if info.interlaced
            || x.checked_add(width)? > info.width
            || y.checked_add(height)? > info.height
            || width < COLS as u32
            || height < ROWS as u32
        {
            return None;
        }
        Some(Self {
            x: x as usize,
            y: y as usize,
            width: width as usize,
            height: height as usize,
            colors: Vec::with_capacity(COLS * ROWS),
        })
    }

    pub(super) fn row(&mut self, y: usize, bytes: &[u8], channels: usize) {
        let row = self.colors.len() / COLS;
        if row >= ROWS || y != self.y + (2 * row + 1) * self.height / (2 * ROWS) {
            return;
        }
        for column in 0..COLS {
            let x = self.x + (2 * column + 1) * self.width / (2 * COLS);
            let data = &bytes[x * channels..];
            self.colors.push(if channels < 3 {
                [data[0]; 3]
            } else {
                [data[0], data[1], data[2]]
            });
        }
    }

    pub(super) fn warnings(&self, desktop: Option<&Self>) -> Vec<&'static str> {
        let mut warnings = Vec::new();
        // Ignore the title bar and edges when checking for an unpainted app.
        let mut center = self
            .colors
            .chunks_exact(COLS)
            .skip(ROWS / 6)
            .take(ROWS * 3 / 4)
            .flat_map(|row| &row[COLS / 8..COLS * 7 / 8]);
        if center
            .next()
            .is_some_and(|first| center.all(|c| c == first))
        {
            warnings
                .push("The sampled window interior is uniform. Check whether the app has painted.");
        }
        // A cursor or blinking caret should not create a warning. A change
        // in more than a tenth of the samples merits inspecting both views.
        if let Some(other) = desktop
            && (self.width, self.height) == (other.width, other.height)
        {
            let changed = self
                .colors
                .iter()
                .zip(&other.colors)
                .filter(|(a, b)| (0..3).any(|i| a[i].abs_diff(b[i]) > 24))
                .count();
            if changed > COLS * ROWS / 10 {
                warnings.push("Window and desktop differ substantially. Inspect both for a transition or obstruction.");
            }
        }
        warnings
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn compare_the_same_region_across_formats_and_ignore_small_changes() {
        let mut window = Samples::new(Area::Window, &png::Info::with_size(128, 96)).unwrap();
        let region = Area::desktop(&json!([[15, 11], [128, 96]])).unwrap();
        let mut screen = Samples::new(region, &png::Info::with_size(160, 120)).unwrap();
        for y in 0..96 {
            let rgb: Vec<_> = (0..128).flat_map(|x| [x, y as u8, 88]).collect();
            let mut rgba = vec![0; 160 * 4];
            for (dst, src) in rgba[15 * 4..].chunks_exact_mut(4).zip(rgb.chunks_exact(3)) {
                dst[..3].copy_from_slice(src);
                dst[3] = 255;
            }
            window.row(y, &rgb, 3);
            screen.row(y + 11, &rgba, 4);
        }
        assert_eq!(window.colors.len(), COLS * ROWS);
        assert_eq!(window.colors, screen.colors);
        screen.colors[..8].fill([255; 3]);
        assert!(window.warnings(Some(&screen)).is_empty());
        screen.colors[..COLS * ROWS / 2].fill([255; 3]);
        assert_eq!(window.warnings(Some(&screen)).len(), 1);
        screen.width *= 2;
        assert!(window.warnings(Some(&screen)).is_empty());
    }

    #[test]
    fn skip_unsupported_or_clipped_regions() {
        let mut info = png::Info::with_size(200, 150);
        for bounds in [
            json!([[-1, 0], [100, 80]]),
            json!([[110, 0], [100, 80]]),
            json!([[0, 100], [100, 80]]),
            json!([[u32::MAX, 0], [100, 80]]),
            json!([[1, 1], [1, 1]]),
        ] {
            assert!(
                Area::desktop(&bounds)
                    .and_then(|a| Samples::new(a, &info))
                    .is_none()
            );
        }
        info.interlaced = true;
        assert!(Samples::new(Area::Window, &info).is_none());
    }
}
