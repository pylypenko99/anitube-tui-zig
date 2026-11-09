//! MP4 (mp4upload.com): сторінка плеєра містить пряме посилання на MP4, яке віддається лише
//! з `Referer` самого mp4upload.

use ureq::Agent;

use super::{Stream, page};
use crate::{
    parse::{BASE, js_string},
    site::{Error, Result},
};

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let html = page(agent, embed, &format!("{BASE}/"))?;
    parse(&html)
}

/// `player.src({type: "video/mp4", src: "https://a4.mp4upload.com:183/d/…/video.mp4"})`.
fn parse(html: &str) -> Result<Stream> {
    if html.trim() == "File was deleted" {
        return Err(Error("файл видалено з хостингу".to_string()));
    }
    let url = html
        .find("player.src(")
        .and_then(|i| js_string(&html[i + "player.src(".len()..], "src"))
        .filter(|url| url.starts_with("https://") || url.starts_with("http://"))
        .ok_or_else(|| Error("змінилася сторінка плеєра".to_string()))?;
    Ok(Stream::new(url).header("Referer", "https://www.mp4upload.com/"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_gives_mp4_with_referer() {
        let stream = parse(include_str!("../../tests/fixtures/mp4upload.html")).unwrap();
        assert_eq!(
            stream.url,
            "https://a4.mp4upload.com:183/d/xkx3cqnlz3b4quuog2sb4p2xcjbcillnxzq7ayx73yezs2xpa2ayayoaae2b64mqbu6f2u22/video.mp4"
        );
        assert_eq!(
            stream.headers,
            [("Referer", "https://www.mp4upload.com/".to_string())]
        );
    }

    #[test]
    fn deleted_file_is_reported() {
        assert_eq!(
            parse("File was deleted").unwrap_err().0,
            "файл видалено з хостингу"
        );
    }
}
