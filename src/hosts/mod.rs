//! Відеохостинги з плеєра anitube: як зі сторінки вбудованого плеєра отримати пряме посилання для mpv.

mod ashdi;
mod fenix;
mod fourshared;
mod gdrive;
mod mega;
mod monstro;
mod moon;
mod mp4upload;
mod peertube;
mod sibnet;
mod tortuga;
pub(crate) mod ufdub;
mod unimay;

use ureq::Agent;

use crate::site::{Error, Result};

/// Пряме посилання на відео: заголовки й доріжки, без яких хостинг його не віддає.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Stream {
    pub url: String,
    pub headers: Vec<(&'static str, String)>,
    /// Окремі аудіодоріжки (PeerTube із розділеним звуком).
    pub audio: Vec<String>,
    pub subtitles: Vec<String>,
    /// На скільки мілісекунд пізніше показувати субтитри.
    pub subtitle_delay_ms: i64,
}

impl Stream {
    fn new(url: String) -> Self {
        Stream {
            url,
            headers: Vec::new(),
            audio: Vec::new(),
            subtitles: Vec::new(),
            subtitle_delay_ms: 0,
        }
    }

    fn header(mut self, name: &'static str, value: impl Into<String>) -> Self {
        self.headers.push((name, value.into()));
        self
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Host {
    Ashdi,
    Fenix,
    FourShared,
    GDrive,
    Mega,
    Monstro,
    Moon,
    Mp4upload,
    PeerTube,
    Sibnet,
    Tortuga,
    Ufdub,
    Unimay,
}

impl Host {
    /// Хостинг за адресою вбудованого плеєра; `None` — плеєр не підтримується.
    pub fn of(embed: &str) -> Option<Host> {
        let domain = domain(embed)?;
        let is = |name: &str| on(domain, name);
        if is("ashdi.vip") {
            Some(Host::Ashdi)
        } else if is("moonanime.net") {
            Some(Host::Moon)
        } else if is("fenixplay.xyz") {
            Some(Host::Fenix)
        } else if is("tortuga.tw") {
            Some(Host::Tortuga)
        } else if is("monstro.online") || is("monstro.site") {
            Some(Host::Monstro)
        } else if is("mega.nz") || is("mega.co.nz") {
            Some(Host::Mega)
        } else if is("mp4upload.com") {
            Some(Host::Mp4upload)
        } else if is("4shared.com") {
            Some(Host::FourShared)
        } else if is("video.sibnet.ru") {
            Some(Host::Sibnet)
        } else if is("drive.google.com") {
            Some(Host::GDrive)
        } else if is("ufdub.com") {
            Some(Host::Ufdub)
        } else if is("unimay.media") {
            Some(Host::Unimay)
        } else if peertube::video(embed).is_some() {
            Some(Host::PeerTube)
        } else {
            None
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Host::Ashdi => "ASHDI",
            Host::Fenix => "FENIX",
            Host::FourShared => "4SHARED",
            Host::GDrive => "GG",
            Host::Mega => "MEGA",
            Host::Monstro => "МОНСТР",
            Host::Moon => "MOON",
            Host::Mp4upload => "MP4",
            Host::PeerTube => "PeerTube",
            Host::Sibnet => "SIB",
            Host::Tortuga => "TRG",
            Host::Ufdub => "UFDUB",
            Host::Unimay => "Unimay",
        }
    }
}

/// Пряме посилання на серію за адресою її вбудованого плеєра.
pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let Some(host) = Host::of(embed) else {
        return Err(Error(
            "цей плеєр не підтримується — o: відкрити серію в браузері".to_string(),
        ));
    };
    let result = match host {
        Host::Ashdi => ashdi::resolve(agent, embed),
        Host::Fenix => fenix::resolve(agent, embed),
        Host::FourShared => fourshared::resolve(agent, embed),
        Host::GDrive => gdrive::resolve(agent, embed),
        Host::Mega => mega::resolve(agent, embed),
        Host::Monstro => monstro::resolve(agent, embed),
        Host::Moon => moon::resolve(agent, embed),
        Host::Mp4upload => mp4upload::resolve(agent, embed),
        Host::PeerTube => peertube::resolve(agent, embed),
        Host::Sibnet => sibnet::resolve(agent, embed),
        Host::Tortuga => tortuga::resolve(agent, embed),
        Host::Ufdub => ufdub::resolve(agent, embed),
        Host::Unimay => unimay::resolve(agent, embed),
    };
    result.map_err(|err| Error(format!("{}: {err}", host.name())))
}

/// Хостинги, яких більше не існує: чому з них не відтворити серію.
pub fn dead(embed: &str) -> Option<&'static str> {
    let domain = domain(embed)?;
    if on(domain, "protonvideo.to") || on(domain, "sblona.com") {
        Some("домен припарковано, відео більше немає")
    } else {
        None
    }
}

/// Домен з адреси: `https://www.example.com/x` → `www.example.com`.
fn domain(url: &str) -> Option<&str> {
    let rest = url.split_once("://")?.1;
    let authority = rest.split(['/', '?', '#']).next()?;
    let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    Some(host.split(':').next().unwrap_or(host)).filter(|h| !h.is_empty())
}

/// `domain` — це `name` або його піддомен.
fn on(domain: &str, name: &str) -> bool {
    domain == name
        || domain
            .strip_suffix(name)
            .is_some_and(|sub| sub.ends_with('.'))
}

/// Список Playerjs `[мітка]адреса,[мітка]адреса` або одна адреса без мітки.
fn playerjs_list(value: &str) -> Vec<(&str, &str)> {
    value
        .split(',')
        .filter_map(|item| {
            let item = item.trim();
            let (label, url) = match item.strip_prefix('[') {
                Some(rest) => rest.split_once(']')?,
                None => ("", item),
            };
            let url = url.trim();
            (url.starts_with("https://") || url.starts_with("http://"))
                .then_some((label.trim(), url))
        })
        .collect()
}

/// Адреса найвищої якості зі списку `[360p]…,[1080p]…`; без міток — перша.
fn best_quality<'a>(list: &[(&str, &'a str)]) -> Option<&'a str> {
    let height = |label: &str| {
        label
            .trim_end_matches(['p', 'P'])
            .parse::<u32>()
            .unwrap_or(0)
    };
    list.iter()
        .rev()
        .max_by_key(|(label, _)| height(label))
        .map(|(_, url)| *url)
}

/// Сторінка, яку браузер відкрив би у фреймі з `referer`.
fn page(agent: &Agent, url: &str, referer: &str) -> Result<String> {
    Ok(agent
        .get(url)
        .header("Referer", referer)
        .call()?
        .body_mut()
        .read_to_string()?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_is_matched_by_domain_and_subdomains() {
        assert_eq!(Host::of("https://ashdi.vip/vod/294356"), Some(Host::Ashdi));
        assert_eq!(Host::of("https://cdn.ashdi.vip/vod/1"), Some(Host::Ashdi));
        assert_eq!(Host::of("https://notashdi.vip/vod/1"), None);
        assert_eq!(Host::of("https://example.com/?u=https://ashdi.vip/"), None);
        assert_eq!(Host::of("ashdi.vip/vod/1"), None);
    }
}
