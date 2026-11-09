//! МОНСТР (monstro.online): сам плеєр більше не працює, але частина відео ще лежить на
//! хостингу secvideo1.online під тим самим номером.

use ureq::Agent;

use super::{Stream, best_quality, playerjs_list};
use crate::{
    parse::js_string,
    site::{Error, Result},
};

/// Номер відео з `https://monstro.online/embed/<номер>/`.
fn video_id(embed: &str) -> Option<&str> {
    let (_, rest) = embed.split_once("/embed/")?;
    let id = rest.split(['/', '?', '#']).next()?;
    (!id.is_empty() && id.bytes().all(|b| b.is_ascii_digit())).then_some(id)
}

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let Some(id) = video_id(embed) else {
        return Err(Error("незрозуміла адреса відео".to_string()));
    };
    let mut response = agent
        .get(format!("https://www.secvideo1.online/embed/{id}/"))
        .config()
        .http_status_as_error(false)
        .build()
        .call()?;
    if response.status() == 404 {
        return Err(Error("відео видалено з хостингу".to_string()));
    }
    if !response.status().is_success() {
        return Err(ureq::Error::StatusCode(response.status().as_u16()).into());
    }
    let html = response.body_mut().read_to_string()?;
    parse(&html)
        .map(Stream::new)
        .ok_or_else(|| Error("змінилася сторінка плеєра".to_string()))
}

/// `new Playerjs({file: "[360p]…,[720p]…,[1080p]…"})` → найвища якість.
fn parse(html: &str) -> Option<String> {
    let config = &html[html.find("new Playerjs(")?..];
    let file = js_string(config, "file")?;
    best_quality(&playerjs_list(&file)).map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_id_is_numeric() {
        assert_eq!(video_id("https://monstro.online/embed/696010/"), Some("696010"));
        assert_eq!(video_id("https://monstro.online/embed/abc/"), None);
    }

    #[test]
    fn best_quality_is_chosen() {
        assert_eq!(
            parse(include_str!("../../tests/fixtures/secvideo.html")).as_deref(),
            Some(
                "https://www.secvideo1.online/get_file/11/ae8a4366103d3587d93c9d2d746c321e4c7324111d/696000/696756/696756.mp4/"
            )
        );
    }
}
