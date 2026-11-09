//! MEGA (mega.nz): файл зашифровано AES-128-CTR ключем з адреси (`#<ключ>`), тому mpv отримує
//! його через локальний HTTP-сервер, який розшифровує запитані діапазони на льоту.

use std::{
    io::{self, BufRead, BufReader, Read, Write},
    net::{Ipv4Addr, TcpListener, TcpStream},
    sync::{Arc, LazyLock, Mutex},
    thread,
    time::Duration,
};

use aes::Aes128;
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use ctr::cipher::{KeyIvInit, StreamCipher, StreamCipherSeek};
use serde_json::Value;
use ureq::Agent;

use super::Stream;
use crate::site::{Error, Result};

type Cipher = ctr::Ctr128BE<Aes128>;

/// Розшифровувач файлу: ключ AES і початковий лічильник CTR.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct FileKey {
    aes: [u8; 16],
    iv: [u8; 16],
}

impl FileKey {
    /// 32-байтовий ключ з посилання: AES = k[0..16] ⊕ k[16..32], IV = k[16..24] і вісім нулів.
    fn unpack(key: &[u8; 32]) -> Self {
        let mut aes = [0; 16];
        for (i, byte) in aes.iter_mut().enumerate() {
            *byte = key[i] ^ key[i + 16];
        }
        let mut iv = [0; 16];
        iv[..8].copy_from_slice(&key[16..24]);
        FileKey { aes, iv }
    }

    /// Розшифровувач потоку, що починається з позиції `offset` у файлі.
    fn cipher(&self, offset: u64) -> Cipher {
        let mut cipher = Cipher::new(&self.aes.into(), &self.iv.into());
        cipher.seek(offset);
        cipher
    }
}

/// Публічне посилання: `/embed/<id>#<ключ>`, `/file/<id>#<ключ>` або старе `#!<id>!<ключ>`.
fn link(url: &str) -> Option<(&str, FileKey)> {
    let (path, fragment) = url.split_once('#')?;
    let (handle, key) = match fragment.strip_prefix('!') {
        Some(rest) => rest.split_once('!')?,
        None => (path.trim_end_matches('/').rsplit('/').next()?, fragment),
    };
    let key: [u8; 32] = URL_SAFE_NO_PAD
        .decode(key.trim_end_matches('='))
        .ok()?
        .try_into()
        .ok()?;
    let valid = !handle.is_empty() && handle.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    valid.then(|| (handle, FileKey::unpack(&key)))
}

pub fn resolve(agent: &Agent, embed: &str) -> Result<Stream> {
    let Some((handle, key)) = link(embed) else {
        return Err(Error("у посиланні немає ключа файлу".to_string()));
    };
    let body = agent
        .post("https://g.api.mega.co.nz/cs?id=0")
        .content_type("application/json")
        .send(format!(r#"[{{"a":"g","g":1,"ssl":2,"p":"{handle}"}}]"#))?
        .body_mut()
        .read_to_string()?;
    let (url, size) = download(&body).map_err(Error)?;
    let proxy = PROXY.as_ref().map_err(|err| Error(err.clone()))?;
    Ok(Stream::new(proxy.add(File { url, size, key })))
}

/// Відповідь API на `{"a":"g"}`: `[{"g": адреса, "s": розмір, …}]` або код помилки.
fn download(body: &str) -> Result<(String, u64), String> {
    let json: Value =
        serde_json::from_str(body).map_err(|e| format!("незрозуміла відповідь MEGA: {e}"))?;
    let item = json.get(0).unwrap_or(&json);
    if let Some(code) = item.as_i64().or_else(|| item["e"].as_i64()) {
        return Err(api_error(code));
    }
    let url = item["g"]
        .as_str()
        .filter(|g| g.starts_with("http"))
        .ok_or("MEGA не віддав адресу завантаження")?;
    let size = item["s"].as_u64().ok_or("MEGA не повідомив розмір файлу")?;
    Ok((url.to_string(), size))
}

fn api_error(code: i64) -> String {
    match code {
        -9 => "файл видалено або посилання недійсне".to_string(),
        -11 | -16 => "файл заблоковано".to_string(),
        -17 => "вичерпано ліміт завантаження MEGA, спробуйте пізніше".to_string(),
        -3 | -4 | -6 => "MEGA перевантажено, спробуйте пізніше".to_string(),
        code => format!("MEGA відповів помилкою {code}"),
    }
}

/// Файл, який віддає локальний сервер.
struct File {
    url: String,
    size: u64,
    key: FileKey,
}

struct Proxy {
    port: u16,
    files: Arc<Mutex<Vec<Arc<File>>>>,
}

/// Сервер запускається з першою серією MEGA і живе до виходу з програми.
static PROXY: LazyLock<Result<Proxy, String>> = LazyLock::new(Proxy::start);

impl Proxy {
    fn start() -> Result<Proxy, String> {
        let failed = |e: io::Error| format!("не вдалося запустити локальний сервер для MEGA: {e}");
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).map_err(failed)?;
        let port = listener.local_addr().map_err(failed)?.port();
        let files: Arc<Mutex<Vec<Arc<File>>>> = Arc::default();
        let shared = Arc::clone(&files);
        // Тайм-аут на кожне читання, а не на весь файл: mpv читає потік, поки дивиться.
        let agent: Agent = Agent::config_builder()
            .timeout_connect(Some(Duration::from_secs(20)))
            .timeout_recv_response(Some(Duration::from_secs(30)))
            .timeout_per_read(Some(Duration::from_secs(30)))
            .build()
            .into();
        thread::spawn(move || {
            for conn in listener.incoming().flatten() {
                let (files, agent) = (Arc::clone(&shared), agent.clone());
                thread::spawn(move || {
                    let _ = serve(conn, &files, &agent);
                });
            }
        });
        Ok(Proxy { port, files })
    }

    /// Адреса, за якою mpv отримає розшифрований файл.
    fn add(&self, file: File) -> String {
        let mut files = self.files.lock().unwrap_or_else(|e| e.into_inner());
        files.push(Arc::new(file));
        format!("http://127.0.0.1:{}/{}", self.port, files.len() - 1)
    }
}

/// Один запит mpv: `GET /<номер> HTTP/1.1` з необов'язковим `Range: bytes=…`.
fn serve(conn: TcpStream, files: &Mutex<Vec<Arc<File>>>, agent: &Agent) -> io::Result<()> {
    let mut reader = BufReader::new(conn.try_clone()?);
    let mut request = String::new();
    reader.read_line(&mut request)?;
    let mut range = None;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line)? == 0 || line.trim().is_empty() {
            break;
        }
        if let Some((name, value)) = line.split_once(':')
            && name.trim().eq_ignore_ascii_case("range")
        {
            range = Some(value.trim().to_string());
        }
    }
    let mut parts = request.split_whitespace();
    let method = parts.next().unwrap_or_default();
    let file = parts
        .next()
        .and_then(|path| path.trim_start_matches('/').parse::<usize>().ok())
        .and_then(|i| files.lock().unwrap_or_else(|e| e.into_inner()).get(i).cloned());
    let mut conn = conn;
    let Some(file) = file else {
        return conn.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    };
    let (start, end) = match range.as_deref().map(|r| byte_range(r, file.size)) {
        None => match file.size.checked_sub(1) {
            Some(last) => (0, last),
            None => {
                return conn.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }
        },
        Some(Some(range)) => range,
        Some(None) => {
            let head = format!(
                "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */{}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                file.size
            );
            return conn.write_all(head.as_bytes());
        }
    };
    let len = end - start + 1;
    let mut head = String::from(if range.is_some() {
        "HTTP/1.1 206 Partial Content\r\n"
    } else {
        "HTTP/1.1 200 OK\r\n"
    });
    head.push_str(&format!(
        "Content-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: {len}\r\nConnection: close\r\n"
    ));
    if range.is_some() {
        head.push_str(&format!("Content-Range: bytes {start}-{end}/{}\r\n", file.size));
    }
    head.push_str("\r\n");
    conn.write_all(head.as_bytes())?;
    if method.eq_ignore_ascii_case("HEAD") {
        return Ok(());
    }
    // MEGA віддає шифровані діапазони за стандартним заголовком Range.
    let mut body = agent
        .get(&file.url)
        .header("Range", format!("bytes={start}-{end}"))
        .call()
        .map_err(io::Error::other)?
        .into_body()
        .into_reader();
    let mut cipher = file.key.cipher(start);
    let mut buf = vec![0; 64 * 1024];
    let mut left = len;
    while left > 0 {
        let n = body.read(&mut buf)?;
        if n == 0 {
            break;
        }
        let chunk = &mut buf[..n.min(usize::try_from(left).unwrap_or(usize::MAX))];
        cipher.apply_keystream(chunk);
        conn.write_all(chunk)?;
        left -= chunk.len() as u64;
    }
    Ok(())
}

/// `bytes=a-b`, `bytes=a-` або `bytes=-n` → включний діапазон у межах файлу;
/// `None`, якщо діапазон поза файлом або незрозумілий.
fn byte_range(value: &str, size: u64) -> Option<(u64, u64)> {
    let spec = value.strip_prefix("bytes=")?.split(',').next()?.trim();
    let (from, to) = spec.split_once('-')?;
    let last = size.checked_sub(1)?;
    let (start, end) = if from.is_empty() {
        let suffix: u64 = to.parse().ok()?;
        (size.checked_sub(suffix.min(size))?, last)
    } else {
        let start: u64 = from.parse().ok()?;
        let end = if to.is_empty() {
            last
        } else {
            to.parse::<u64>().ok()?.min(last)
        };
        (start, end)
    };
    (start <= end).then_some((start, end))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn link_forms_give_handle_and_key() {
        let (handle, key) = link(
            "https://mega.nz/embed/xmwyjZwS#24X7aXx8UNqGY3eOFmtGrjMfenzD3nsB6ywSYewytXU",
        )
        .unwrap();
        assert_eq!(handle, "xmwyjZwS");
        let (old_handle, old_key) =
            link("https://mega.nz/#!xmwyjZwS!24X7aXx8UNqGY3eOFmtGrjMfenzD3nsB6ywSYewytXU").unwrap();
        assert_eq!((old_handle, old_key), (handle, key));
        assert!(link("https://mega.nz/embed/xmwyjZwS").is_none());
        assert!(link("https://mega.nz/embed/xmwyjZwS#short").is_none());
    }

    #[test]
    fn ranges_are_clamped_to_the_file() {
        assert_eq!(byte_range("bytes=0-", 1000), Some((0, 999)));
        assert_eq!(byte_range("bytes=100-199", 1000), Some((100, 199)));
        assert_eq!(byte_range("bytes=900-5000", 1000), Some((900, 999)));
        assert_eq!(byte_range("bytes=-100", 1000), Some((900, 999)));
        assert_eq!(byte_range("bytes=-5000", 1000), Some((0, 999)));
        assert_eq!(byte_range("bytes=1000-", 1000), None);
        assert_eq!(byte_range("bytes=5-1", 1000), None);
        assert_eq!(byte_range("bytes=0-", 0), None);
        assert_eq!(byte_range("items=0-1", 1000), None);
    }

    #[test]
    fn api_errors_are_explained() {
        assert_eq!(download("[-9]").unwrap_err(), "файл видалено або посилання недійсне");
        assert_eq!(download("-17").unwrap_err(), api_error(-17));
        assert_eq!(
            download(r#"[{"s": 42, "g": "https://gfs.userstorage.mega.co.nz/dl/x"}]"#),
            Ok(("https://gfs.userstorage.mega.co.nz/dl/x".to_string(), 42))
        );
    }
}
