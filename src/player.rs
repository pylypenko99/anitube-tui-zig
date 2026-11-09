//! Запуск зовнішнього відеоплеєра (типово mpv).

use std::{
    env,
    ffi::OsString,
    io,
    path::Path,
    process::{Child, Command, Stdio},
};

use crate::hosts::Stream;

pub struct Player {
    program: OsString,
    mpv: bool,
}

impl Player {
    /// Пріоритет: `--player`, змінна `ANITUBE_PLAYER`, mpv поруч із програмою, `mpv` з PATH.
    pub fn new(explicit: Option<OsString>) -> Self {
        let program = explicit
            .or_else(|| env::var_os("ANITUBE_PLAYER").filter(|p| !p.is_empty()))
            .or_else(bundled_mpv)
            .unwrap_or_else(|| OsString::from("mpv"));
        let mpv = Path::new(&program)
            .file_stem()
            .is_some_and(|stem| stem.eq_ignore_ascii_case("mpv"));
        Player { program, mpv }
    }

    pub fn name(&self) -> String {
        self.program.to_string_lossy().into_owned()
    }

    /// Запускає плеєр у фоні. Вивід mpv читається, щоб знати, чим скінчилося відтворення.
    /// Заголовки й субтитри хостингу отримує лише mpv: іншим плеєрам передається тільки посилання.
    pub fn spawn(&self, stream: &Stream, title: &str) -> io::Result<Child> {
        let mut cmd = Command::new(&self.program);
        if self.mpv {
            cmd.arg(format!("--force-media-title={title}"))
                .arg("--ytdl=no");
            for (name, value) in &stream.headers {
                cmd.arg(match *name {
                    "Referer" => format!("--referrer={value}"),
                    "User-Agent" => format!("--user-agent={value}"),
                    _ => format!("--http-header-fields-append={name}: {value}"),
                });
            }
            for track in &stream.audio {
                cmd.arg(format!("--audio-file={track}"));
            }
            for subtitle in &stream.subtitles {
                cmd.arg(format!("--sub-file={subtitle}"));
            }
            if stream.subtitle_delay_ms != 0 {
                let seconds = stream.subtitle_delay_ms as f64 / 1000.0;
                cmd.arg(format!("--sub-delay={seconds}"));
            }
        }
        cmd.arg(&stream.url)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
    }
}

/// Портативний mpv, покладений поруч із anitube-tui (зручно для Windows).
fn bundled_mpv() -> Option<OsString> {
    let exe = env::current_exe().ok()?;
    let mpv = exe
        .parent()?
        .join(if cfg!(windows) { "mpv.exe" } else { "mpv" });
    mpv.is_file().then(|| mpv.into_os_string())
}

/// Рядок стану mpv `AV: 00:01:02 / 00:23:50 (4%) A-V: …` → `00:01:02 / 00:23:50 (4%)`.
pub fn progress(line: &str) -> Option<String> {
    let (paused, line) = match line.strip_prefix("(Paused) ") {
        Some(rest) => (true, rest),
        None => (false, line),
    };
    let line = line.strip_prefix("(Buffering) ").unwrap_or(line);
    let rest = ["AV: ", "A: ", "V: "]
        .iter()
        .find_map(|prefix| line.strip_prefix(prefix))?;
    let end = rest.find(')').map_or(rest.len(), |i| i + 1);
    let time = rest[..end].trim();
    Some(if paused {
        format!("пауза {time}")
    } else {
        time.to_string()
    })
}

/// Причина виходу mpv: `Exiting... (End of file)` → `End of file`.
pub fn exit_reason(line: &str) -> Option<&str> {
    line.strip_prefix("Exiting... (")?.strip_suffix(')')
}
