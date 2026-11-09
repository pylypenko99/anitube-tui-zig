//! SIB (video.sibnet.ru): сторінка плеєра містить посилання `/v/<хеш>/<номер>.mp4`, яке
//! віддається лише з `Referer` цієї сторінки. В Україні сайт заблоковано.

use ureq::Agent;

use super::Stream;
use crate::{
    parse::{BASE, js_string},
    site::{Error, Result},
};

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let bytes = agent
        .get(embed)
        .header("Referer", format!("{BASE}/"))
        .call()
        .map_err(|err| match err {
            ureq::Error::ConnectionFailed | ureq::Error::Io(_) | ureq::Error::Timeout(_) => Error(
                "сайт недоступний (з України sibnet заблоковано)".to_string(),
            ),
            other => other.into(),
        })?
        .body_mut()
        .read_to_vec()?;
    // Сторінка у windows-1251, але потрібне посилання — ASCII.
    let path = parse(&String::from_utf8_lossy(&bytes))
        .ok_or_else(|| Error("відео видалено або змінилася сторінка плеєра".to_string()))?;
    Ok(Stream::new(format!("https://video.sibnet.ru{path}")).header("Referer", embed))
}

/// `player.src([{src: "/v/<хеш>/<номер>.mp4", type: "video/mp4"}])`.
fn parse(html: &str) -> Option<String> {
    let config = &html[html.find("player.src(")?..];
    js_string(config, "src").filter(|src| src.starts_with("/v/") && src.ends_with(".mp4"))
}
