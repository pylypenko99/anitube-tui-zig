//! ASHDI (ashdi.vip): сторінка плеєра містить пряме HLS-посилання.

use ureq::Agent;

use super::{Stream, page};
use crate::{
    parse::{BASE, js_string},
    site::{Error, Result},
};

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let html = page(agent, embed, &format!("{BASE}/"))?;
    parse(&html)
        .map(Stream::new)
        .ok_or_else(|| Error("плеєр не віддав посилання на відео".to_string()))
}

/// `new Playerjs({file: '…/index.m3u8'})`.
fn parse(html: &str) -> Option<String> {
    let config = html.find("new Playerjs(").map_or(html, |i| &html[i..]);
    let file = js_string(config, "file")?;
    let file = file.trim();
    (file.starts_with("https://") || file.starts_with("http://")).then(|| file.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_gives_hls_url() {
        assert_eq!(
            parse(include_str!("../../tests/fixtures/ashdi.html")).as_deref(),
            Some(
                "https://ashdi.vip/video09/1/new/bagryana_maska/s01/s01ep01_294356/hls/DK6Xi3WMjuRZmhH+Bow=/index.m3u8"
            )
        );
    }
}
