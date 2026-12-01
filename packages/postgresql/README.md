# PostgreSQL

构建 PostgreSQL 服务端、客户端、libpq 和上游扩展，并将预构建的依赖打包到同一个可迁移前缀。默认版本为 18.4。使用 `--postgresql-version=19.0` 可构建 [PostgreSQL 19.0](https://www.postgresql.org/ftp/source/v19.0/)，沿用 `postgresql_dependencies-18`。

默认镜像为 `ghcr.io/zarraxx/develop_suit:llvm-with-mingw64-18.1.8`。支持 `x86_64-unknown-linux-gnu`、`aarch64-unknown-linux-gnu`、`riscv64-unknown-linux-gnu`、`loongarch64-unknown-linux-gnu` 和 `x86_64-w64-windows-gnu`。在 x86_64 主机上构建其他 Linux 架构时需要相应的 QEMU user-mode 程序。

```bash
triple=x86_64-unknown-linux-gnu
./packages/postgresql/build.sh --target="$triple" --postgresql-version=19.0 \
  --postgresql-deps-archive="/path/to/postgresql_dependencies-18-${triple}.tar.xz" \
  --jobs=4
```

源码默认从 `https://ftp.postgresql.org/pub/source/v19.0/postgresql-19.0.tar.bz2` 下载，也可用 `--postgresql-archive` 指定本地文件。可将同目标的 Python、Perl 和 Tcl tarball 放到 `packages/postgresql/build/inputs/`，构建时会合并其前缀并启用对应的 PL。x86_64 和 aarch64 Linux 默认尝试启用 LLVM/JIT，aarch64 需要对应的 `llvmsdk-18.1.8`，可通过 `--llvmsdk-archive` 传入。

GitHub Actions 的 `package_postgresql` 工作流接受 `postgresql_version=19.0`，默认选择 `postgresql_dependencies-18` 的 Release 和资产前缀。工作流覆盖全部五个目标，并复用默认的 Python 3.14.5、Perl 5.42.2、Tcl 8.6.18 和适用目标的 LLVM SDK 18.1.8。试编译时可设置 `publish_release=false`，在 Actions 中查看构建产物。

## Linux

使用 `meson setup "$POSTGRESQL_BUILD_DIR" "$POSTGRESQL_SOURCE_DIR" --cross-file="$MESON_CROSS_FILE" --prefix="$SDK_PREFIX" --buildtype=release --wrap-mode=nofallback`。主要选项为 `-Dssl=openssl`、`-Duuid=e2fs` 和 `-D{icu,ldap,libnuma,liburing,pam,libxml,libxslt,gssapi,zlib,readline,lz4,zstd,systemd}=enabled`（逐项传入）。语言与 JIT 选项由实际输入决定。使用 `meson compile -C "$POSTGRESQL_BUILD_DIR" -j "$JOBS"` 编译，再用 `DESTDIR="$stage_dir" meson install -C "$POSTGRESQL_BUILD_DIR"` 安装并合并到输出前缀。时区数据取自 `/usr/share/zoneinfo`。

## MinGW

应用 `mount_root/patch/` 中的 MinGW 补丁后，在构建目录运行 `configure --build="$CONFIGURE_BUILD_TRIPLE" --host=x86_64-w64-mingw32 --prefix="$SDK_PREFIX"`。主要选项为 `--with-system-tzdata="$SDK_PREFIX/share/timezone"` 和 `--with-{icu,openssl,libxml,libxslt,zlib,readline,lz4,zstd}`（逐项传入），按输入启用 Perl、Python 和 Tcl。使用 `make -j "$JOBS" world-bin` 编译，`make install-world-bin` 安装。打包时生成时区数据并保留 `.dll.a` 导入库和 PGXS 所需的归档。

输出前缀位于 `packages/postgresql/build/out/postgresql-<version>-<triple>/`，包含 `bin/`、`lib/`、`include/`、`share/` 和 `README.postgresql`。构建脚本移除文档及普通静态库，生成可迁移的 `pg_config`，修正 Linux ELF 的 RPATH，并检查关键文件。最终归档位于 `packages/postgresql/build/dist/postgresql-<version>-<triple>.tar.xz`。
