//! A QR code made of characters, two rows of it in each line.

use qrcodegen::{QrCode, QrCodeEcc};

/// The standard asks for 4. With 2, the code fits into a window of the usual size, and phones read it just as well.
const MARGIN: i32 = 2;
/// Always black on white, whatever the colors of the terminal are.
const COLORS: (&str, &str) = ("\x1b[38;2;0;0;0;48;2;255;255;255m", "\x1b[0m");

pub struct Drawing {
    pub lines: Vec<String>,
    pub width: usize,
}

/// Without `colored`, for a pipe or a file, the dark parts are the ones that get printed.
pub fn draw(text: &str, colored: bool) -> Drawing {
    let code = QrCode::encode_text(text, QrCodeEcc::Medium).expect("a line is short enough");
    let side = -MARGIN..code.size() + MARGIN;
    // Outside of the code everything is light.
    let line = |y: i32| -> String {
        let half = |x: i32| match (code.get_module(x, y), code.get_module(x, y + 1)) {
            (true, true) => '█',
            (true, false) => '▀',
            (false, true) => '▄',
            (false, false) => ' ',
        };
        side.clone().map(half).collect()
    };
    let (on, off) = if colored { COLORS } else { ("", "") };
    Drawing { lines: side.clone().step_by(2).map(|y| format!("{on}{}{off}", line(y))).collect(), width: side.len() }
}

#[cfg(test)]
mod tests {
    use super::*;

    const LINE: &str = "lgtm-notifier://pair/1/hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo";

    /// How it looks on a screen, read by a program that is not ours.
    fn read(lines: &[String], dark: bool) -> Option<String> {
        const SCALE: usize = 4;
        let rows: Vec<Vec<char>> = lines.iter().map(|l| l.chars().collect()).collect();
        // Around it is the background of the terminal.
        let edge = 3;
        let (width, height) = (rows[0].len() + 2 * edge, rows.len() * 2 + 2 * edge);
        let is_dark = |x: usize, y: usize| {
            let c = y.checked_sub(edge).and_then(|y| rows.get(y / 2).map(|r| (r, y % 2))).and_then(|(r, half)| Some((*r.get(x.checked_sub(edge)?)?, half)));
            c.map_or(dark, |(c, half)| matches!((c, half), ('█', _) | ('▀', 0) | ('▄', 1)))
        };
        let mut image = rqrr::PreparedImage::prepare_from_greyscale(width * SCALE, height * SCALE, |x, y| if is_dark(x / SCALE, y / SCALE) { 0 } else { 255 });
        image.detect_grids().first().and_then(|g| g.decode().ok()).map(|(_, text)| text)
    }

    #[test]
    fn someone_else_can_read_it() {
        let plain = draw(LINE, false);
        for dark in [false, true] {
            assert_eq!(read(&plain.lines, dark).as_deref(), Some(LINE), "dark: {dark}");
        }
        let colored = draw(LINE, true);
        assert!(colored.lines.iter().zip(&plain.lines).all(|(c, p)| *c == format!("{}{p}{}", COLORS.0, COLORS.1)));
        assert_eq!((plain.width, plain.lines.len()), (41, 21));
        assert!(plain.lines.iter().all(|l| l.chars().count() == 41 && !l.contains('\x1b')));
    }
}
