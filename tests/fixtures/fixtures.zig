//! Збережені сторінки сайту й плеєрів: тести працюють на них без мережі.

pub const catalog = @embedFile("catalog.html");
pub const search = @embedFile("search.html");
pub const search_empty = @embedFile("search_empty.html");
pub const anime = @embedFile("anime.html");
pub const playlist = @embedFile("playlist.json");
pub const ashdi = @embedFile("ashdi.html");
pub const secvideo = @embedFile("secvideo.html");
pub const fourshared = @embedFile("4shared.html");
pub const mp4upload = @embedFile("mp4upload.html");
pub const unimay = @embedFile("unimay.html");
pub const unimay_missing = @embedFile("unimay_missing.html");
pub const moon = @embedFile("moon.html");
pub const tortuga = @embedFile("tortuga.html");
pub const tortuga_subtitles = @embedFile("tortuga_subtitles.html");
pub const fenix = @embedFile("fenix.html");
pub const fenix_episode = @embedFile("fenix_episode.json");
pub const peertube = @embedFile("peertube.json");
pub const peertube_master = @embedFile("peertube_master.m3u8");
pub const peertube_master_audio = @embedFile("peertube_master_audio.m3u8");
pub const ufdub = @embedFile("ufdub.html");
pub const cookies = @embedFile("cookies.sqlite");
pub const cookies_wal = @embedFile("cookies.sqlite-wal");
pub const cookies_check = @embedFile("cookies_check.sqlite");
