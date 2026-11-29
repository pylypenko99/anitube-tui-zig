# Maintainer: anitube-tui <anitube-tui@local>
# Публічний репозиторій проєкту; саме звідси AUR-збірка бере джерела.
_repo="https://github.com/pylypenko99/anitube-tui-zig.git"

pkgname=anitube-tui-git
pkgver=r3.b63eb34
pkgrel=1
pkgdesc="Terminal client for anitube.in.ua written in Zig"
arch=('x86_64' 'aarch64')
url="https://github.com/pylypenko99/anitube-tui-zig"
# У проєкті ще немає файла ліцензії. Після додавання LICENSE замініть
# 'unknown' на відповідний SPDX-ідентифікатор.
license=('unknown')
depends=('mpv' 'xdg-utils')
makedepends=('git' 'zig>=0.17.1')
optdepends=(
  'firefox: log in with your existing Firefox profile'
  'chromium: isolated browser window for logging in'
  'brave-bin: isolated browser window for logging in'
  'google-chrome: isolated browser window for logging in'
)
provides=('anitube-tui')
conflicts=('anitube-tui')
source=("$pkgname::git+$_repo")
sha256sums=('SKIP')

pkgver() {
  cd "$pkgname"
  printf 'r%s.%s' "$(git rev-list --count HEAD)" "$(git rev-parse --short HEAD)"
}

build() {
  cd "$pkgname"
  ZIG_GLOBAL_CACHE_DIR="$srcdir/.zig-global-cache" \
    zig build -Doptimize=ReleaseFast \
      --prefix "$srcdir/zig-out" \
      --cache-dir "$srcdir/.zig-cache"
}

check() {
  cd "$pkgname"
  ZIG_GLOBAL_CACHE_DIR="$srcdir/.zig-global-cache" \
    zig build test -Doptimize=ReleaseFast \
      --cache-dir "$srcdir/.zig-cache"
}

package() {
  install -Dm755 "$srcdir/zig-out/bin/anitube-tui" "$pkgdir/usr/bin/anitube-tui"
  install -Dm644 "$pkgname/README.md" "$pkgdir/usr/share/doc/$pkgname/README.md"
}
