//! 4SHARED (4shared.com): вбудований плеєр показує повну копію відео `preview.mp4`.

use scraper::{Html, Selector};
use ureq::Agent;

use super::{Stream, page};
use crate::{
    parse::BASE,
    site::{Error, Result},
};

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let html = page(agent, embed, &format!("{BASE}/"))?;
    parse(&html)
}

/// `<video><source src="https://dc….4shared.com/img/…/preview.mp4" type="video/mp4"></video>`.
fn parse(html: &str) -> Result<Stream> {
    let doc = Html::parse_document(html);
    if doc
        .select(&Selector::parse(".error4shared").expect("valid CSS selector"))
        .next()
        .is_some()
    {
        return Err(Error("файл видалено з хостингу".to_string()));
    }
    doc.select(&Selector::parse("video source[src]").expect("valid CSS selector"))
        .filter_map(|source| source.value().attr("src"))
        .find(|src| src.starts_with("https://") || src.starts_with("http://"))
        .map(|src| Stream::new(src.to_string()))
        .ok_or_else(|| Error("змінилася сторінка плеєра".to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_gives_preview_mp4() {
        let stream = parse(include_str!("../../tests/fixtures/4shared.html")).unwrap();
        assert!(stream.url.starts_with("https://dc570.4shared.com/img/XS8nbwSMea/"));
        assert!(stream.url.ends_with("/preview.mp4"));
        assert!(stream.headers.is_empty());
    }

    #[test]
    fn missing_file_is_reported() {
        let html = r#"<body><div class="error4shared">This file is not available any more</div></body>"#;
        assert_eq!(parse(html).unwrap_err().0, "файл видалено з хостингу");
    }
}
