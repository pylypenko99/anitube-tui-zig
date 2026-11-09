//! anitube-tui — термінальний клієнт для anitube.in.ua.

mod app;
mod hosts;
mod parse;
mod player;
mod site;
mod ui;

use std::{ffi::OsString, process::ExitCode};

const USAGE: &str = "\
anitube-tui — перегляд anitube.in.ua у терміналі

Використання: anitube-tui [--player <програма>]

  --player <програма>  відеоплеєр (типово mpv; або змінна ANITUBE_PLAYER)
  -h, --help           ця довідка
  -V, --version        версія

Клавіші описано в самій програмі: натисніть ?.
";

fn main() -> ExitCode {
    let mut player: Option<OsString> = None;
    let mut args = std::env::args_os().skip(1);
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("-h" | "--help") => {
                print!("{USAGE}");
                return ExitCode::SUCCESS;
            }
            Some("-V" | "--version") => {
                println!("anitube-tui {}", env!("CARGO_PKG_VERSION"));
                return ExitCode::SUCCESS;
            }
            Some("--player") => match args.next() {
                Some(program) => player = Some(program),
                None => {
                    eprintln!("--player: не вказано програму");
                    return ExitCode::from(2);
                }
            },
            Some(flag) if flag.starts_with("--player=") => {
                player = Some(OsString::from(&flag["--player=".len()..]));
            }
            _ => {
                eprintln!("Невідомий параметр: {}\n\n{USAGE}", arg.to_string_lossy());
                return ExitCode::from(2);
            }
        }
    }

    let app = app::App::new(site::Site::new(), player::Player::new(player));
    let mut terminal = match ratatui::try_init() {
        Ok(terminal) => terminal,
        Err(err) => {
            ratatui::restore();
            eprintln!("Не вдалося підготувати термінал: {err}");
            return ExitCode::FAILURE;
        }
    };
    let result = app.run(&mut terminal);
    ratatui::restore();
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("Помилка термінала: {err}");
            ExitCode::FAILURE
        }
    }
}
