//! GG (drive.google.com): файл віддається напряму через `drive.usercontent.google.com`
//! з обходом вірусного попередження; більшість файлів на сайті вже видалено.

use ureq::Agent;

use super::Stream;
use crate::site::{Error, Result};

/// Ідентифікатор файлу з `https://drive.google.com/file/d/<id>/preview`.
fn file_id(embed: &str) -> Option<&str> {
    let (_, rest) = embed.split_once("/file/d/")?;
    let id = rest.split(['/', '?', '#']).next()?;
    (!id.is_empty()).then_some(id)
}

/// Пряме посилання на файл: `confirm=t` обходить сторінку «вірусне попередження».
fn download_url(id: &str) -> String {
    format!("https://drive.usercontent.google.com/download?id={id}&export=download&confirm=t")
}

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let Some(id) = file_id(embed) else {
        return Err(Error("незрозуміла адреса файлу".to_string()));
    };
    let url = download_url(id);
    // Дешевий запит двох байтів перевіряє файл до того, як mpv почне завантаження.
    let response = agent
        .get(&url)
        .header("Range", "bytes=0-1")
        .config()
        .http_status_as_error(false)
        .build()
        .call()?;
    match response.status().as_u16() {
        200 | 206 => {}
        404 => return Err(Error("файл видалено з Google Drive".to_string())),
        code => return Err(ureq::Error::StatusCode(code).into()),
    }
    let html_page = response
        .headers()
        .get("content-type")
        .and_then(|value| value.to_str().ok())
        .is_some_and(|t| t.contains("text/html"));
    if html_page {
        return Err(Error(
            "Google обмежив завантаження цього файла, спробуйте пізніше".to_string(),
        ));
    }
    Ok(Stream::new(url))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embed_url_gives_file_id() {
        assert_eq!(
            file_id("https://drive.google.com/file/d/1ijMTPplqF-_Hpdf6Mgb3sDKI_AJeitg9/preview"),
            Some("1ijMTPplqF-_Hpdf6Mgb3sDKI_AJeitg9")
        );
        assert_eq!(
            file_id("https://drive.google.com/file/d/1ijMTPplqF/view?usp=sharing"),
            Some("1ijMTPplqF")
        );
        assert_eq!(file_id("https://drive.google.com/drive/folders/x"), None);
    }

    #[test]
    fn download_url_bypasses_virus_scan() {
        assert_eq!(
            download_url("1ijMTPplqF"),
            "https://drive.usercontent.google.com/download?id=1ijMTPplqF&export=download&confirm=t"
        );
    }
}
