# anitube-tui

Термінальний клієнт для [anitube.in.ua](https://anitube.in.ua) для Linux і Windows.

- каталог новинок, пошук, жанри та роки; наступні сторінки догружаються під час гортання;
- опис аніме: рік, жанри, серії, переклад, озвучення, рейтинг;
- вибір варіанта серій (озвучення або субтитри → студія → плеєр);
- перегляд у [mpv](https://mpv.io) з автопродовженням: після кінця серії сама вмикається наступна;
- серії з плеєрів, що не віддають прямого посилання (FENIX, MOON, TRG тощо), відкриваються в браузері.

## Що потрібно

- **mpv**:
  - Linux: пакет `mpv` з репозиторію дистрибутива;
  - Windows: `winget install -e --id shinchiro.mpv` або збірка з <https://mpv.io/installation/>. Можна просто покласти `mpv.exe` поруч з `anitube-tui.exe`.
- Термінал із Unicode: на Windows підійде Windows Terminal.

## Збирання

Потрібен [Rust](https://rustup.rs) 1.88 або новіший.

```sh
cargo build --release
# Linux:   target/release/anitube-tui
# Windows: target\release\anitube-tui.exe
```

Збірка для Windows на Linux через [zig](https://ziglang.org) і [cargo-zigbuild](https://github.com/rust-cross/cargo-zigbuild):

```sh
rustup target add x86_64-pc-windows-gnu
cargo install cargo-zigbuild
cargo zigbuild --release --target x86_64-pc-windows-gnu
# target/x86_64-pc-windows-gnu/release/anitube-tui.exe
```

## Запуск

```sh
anitube-tui                     # плеєр — mpv
anitube-tui --player /шлях/до/mpv
ANITUBE_PLAYER=vlc anitube-tui  # інший плеєр отримає лише посилання на відео
```

Плеєр шукається в такому порядку: `--player`, змінна `ANITUBE_PLAYER`, `mpv` поруч із програмою, `mpv` з `PATH`.

## Клавіші

| Клавіша | Дія |
|---|---|
| `↑` `↓` / `j` `k`, `PgUp` `PgDn`, `Home` `End` | вибір у списку |
| `Enter` / `→` | відкрити аніме; на сторінці аніме — дивитися серію |
| `/` або `s` | пошук |
| `g` / `y` | жанри / роки |
| `n` | новинки |
| `Tab`, `←` `→` | на сторінці аніме: перемикання між варіантами й серіями |
| `o` | відкрити аніме або вибрану серію в браузері |
| `a` | увімкнути або вимкнути автопродовження |
| `x` | зупинити відтворення |
| `r` | оновити або повторити після помилки |
| `Esc` | назад |
| `?` | довідка |
| `q` | вихід (mpv теж закривається) |

## Як це працює

1. Списки — це звичайні сторінки сайту на DLE: `/anime/`, `/anime/<жанр>/`, `/xfsearch/year/<рік>/` і пошук `index.php?do=search`.
2. Список серій дає `POST /engine/ajax/playlists.php` з `news_id` і `dle_login_hash` зі сторінки аніме. Відповідь — дерево «категорія → студія → плеєр → серії».
3. Сторінка плеєра ASHDI містить пряме HLS-посилання (`.m3u8`), його отримує mpv.
4. Інші плеєри захищені JS, тому вони відкриваються в браузері.

Якщо сайт змінить розмітку, розбір треба оновити в `src/parse.rs`. Тести працюють на збережених сторінках з `tests/fixtures` і не потребують мережі:

```sh
cargo test
```
