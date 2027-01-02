# Upstream Source Record: md4c

- **Library**: MD4C (Markdown parser for C)
- **Official Repository**: `https://github.com/mity/md4c`
- **Pinned Version**: `0.6.0`
- **Pinned Tag**: `v0.6.0` (tag object `d4eeb1ace5d0a64d6a1245e97bf9c8105c4f3df7`)
- **Pinned Commit SHA**: `7fc1815a5eeba2af7d6120a76202bf59f3b6e6e4`
- **License**: MIT License (see `vendor/md4c/LICENSE`)
- **Local Modifications**: None (unmodified upstream `src/` core files and `LICENSE.md` copied as `LICENSE`; no demo, `md2html`, test suite, or CMake files included).

## Included Files

- `md4c.h` (from upstream `src/md4c.h`)
- `md4c.c` (from upstream `src/md4c.c`)
- `md4c-html.h` (from upstream `src/md4c-html.h`)
- `md4c-html.c` (from upstream `src/md4c-html.c`)
- `entity.h` (from upstream `src/entity.h`)
- `entity.c` (from upstream `src/entity.c`)
- `LICENSE` (from upstream `LICENSE.md`)
- `SOURCE.md` (this provenance record)

## Build Verification

- Offline C99 build verified with `-std=c99 -Wall -Wextra -Werror` on:
  - Host `clang` and `gcc`
  - Theos cross-compiler (`arm64-apple-ios7.0`, `iPhoneOS11.4.sdk`)
