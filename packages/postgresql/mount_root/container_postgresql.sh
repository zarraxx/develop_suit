#!/usr/bin/env bash

set -euo pipefail

SHELL_TOOLS_DIR="${SHELL_TOOLS_DIR:-/work/shell_tools}"
source "${SHELL_TOOLS_DIR}/tools.sh"

log() {
  echo "==> $*" >&2
}

apply_source_patch_once() {
  local source_dir="$1"
  local patch_path="$2"
  local patch_name=""

  patch_name="$(basename "$patch_path")"
  if [[ ! -f "${source_dir}/.patched-${patch_name}" ]]; then
    (
      cd "$source_dir"
      patch -p1 -i "$patch_path"
    )
    touch "${source_dir}/.patched-${patch_name}"
  fi
}

download_archive() {
  local url="$1"
  local archive_name="$2"

  mkdir -p "$CACHE_DIR"
  if [[ ! -s "${CACHE_DIR}/${archive_name}" ]]; then
    rm -f "${CACHE_DIR:?}/${archive_name}" "${CACHE_DIR}/${archive_name}.tmp"
    log "Downloading ${archive_name}"
    curl -L --fail --retry 3 -o "${CACHE_DIR}/${archive_name}.tmp" "$url"
    mv "${CACHE_DIR}/${archive_name}.tmp" "${CACHE_DIR}/${archive_name}"
  fi
}

extract_archive_source() {
  local source_dir="$1"
  local archive_path="$2"
  local marker_path="$3"
  local archive_name=""
  local archive_marker="${source_dir}/.source-archive"

  archive_name="$(basename "$archive_path")"
  if [[ ! -e "${source_dir}/${marker_path}" ]] \
      || [[ ! -f "$archive_marker" ]] \
      || ! grep -qx "$archive_name" "$archive_marker"; then
    rm -rf "$source_dir"
    mkdir -p "$source_dir"
    tar -xf "$archive_path" -C "$source_dir" --strip-components=1
    printf '%s\n' "$archive_name" >"$archive_marker"
  fi

  [[ -e "${source_dir}/${marker_path}" ]] || die "invalid source tree: ${source_dir}"
}

write_clang_wrapper() {
  local wrapper_path="$1"
  local real_compiler="$2"

  cat >"$wrapper_path" <<EOF
#!/bin/sh
exec "${real_compiler}" --target="${TARGET_TRIPLE}" --sysroot="${SYSROOT}" "\$@"
EOF
  chmod +x "$wrapper_path"
}

write_exec_wrapper() {
  local wrapper_path="$1"
  local real_tool="$2"

  cat >"$wrapper_path" <<EOF
#!/bin/sh
exec "${real_tool}" "\$@"
EOF
  chmod +x "$wrapper_path"
}

write_llvm_config_wrapper() {
  local wrapper_path="$1"
  local real_tool="$2"

  cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

llvm_runtime_root="${POSTGRESQL_LLVM_ROOT}"
llvm_tool_root="${LLVM_ROOT}"
llvm_version="${LLVM_VERSION}"
target_triple="${TARGET_TRIPLE}"
real_tool="${real_tool}"

components="engine debuginfodwarf orcjit passes native perfjitevents"
libs="-lLLVM"
system_libs=""
cppflags="-I\${llvm_runtime_root}/include"
ldflags="-L\${llvm_runtime_root}/lib"
cxxflags="-std=c++17"

if [[ "\$#" -eq 0 ]]; then
  printf '%s\n' "\${llvm_runtime_root}"
  exit 0
fi

want_cppflags=0
want_cxxflags=0
want_ldflags=0
want_libs=0
want_system_libs=0
for arg in "\$@"; do
  case "\$arg" in
    --version)
      printf '%s\n' "\${llvm_version}"
      exit 0
      ;;
    --prefix)
      printf '%s\n' "\${llvm_runtime_root}"
      exit 0
      ;;
    --bindir)
      printf '%s\n' "\${llvm_tool_root}/bin"
      exit 0
      ;;
    --includedir)
      printf '%s\n' "\${llvm_runtime_root}/include"
      exit 0
      ;;
    --libdir)
      printf '%s\n' "\${llvm_runtime_root}/lib"
      exit 0
      ;;
    --cppflags)
      want_cppflags=1
      ;;
    --ldflags)
      want_ldflags=1
      ;;
    --cxxflags)
      want_cxxflags=1
      ;;
    --components)
      printf '%s\n' "\${components}"
      exit 0
      ;;
    --targets-built)
      printf '%s\n' "all"
      exit 0
      ;;
    --host-target|--default-target-triple)
      printf '%s\n' "\${target_triple}"
      exit 0
      ;;
    --shared-mode)
      printf '%s\n' "shared"
      exit 0
      ;;
    --has-rtti)
      printf '%s\n' "YES"
      exit 0
      ;;
    --link-shared|--link-static)
      ;;
    --libs)
      want_libs=1
      ;;
    --system-libs)
      want_system_libs=1
      ;;
  esac
done

if [[ "\$want_cppflags" -eq 1 || "\$want_cxxflags" -eq 1 || "\$want_ldflags" -eq 1 || "\$want_libs" -eq 1 || "\$want_system_libs" -eq 1 ]]; then
  output=""
  append_output() {
    [[ -n "\$1" ]] || return 0
    if [[ -n "\$output" ]]; then
      output="\${output} \$1"
    else
      output="\$1"
    fi
  }

  if [[ "\$want_cppflags" -eq 1 ]]; then
    append_output "\${cppflags}"
  fi
  if [[ "\$want_cxxflags" -eq 1 ]]; then
    append_output "\${cxxflags}"
  fi
  if [[ "\$want_ldflags" -eq 1 ]]; then
    append_output "\${ldflags}"
  fi
  if [[ "\$want_libs" -eq 1 ]]; then
    append_output "\${libs}"
  fi
  if [[ "\$want_system_libs" -eq 1 ]]; then
    append_output "\${system_libs}"
  fi

  printf '%s\n' "\${output}"
  exit 0
fi

if [[ -x "\${real_tool}" && "${ARCH}" == "x86_64" ]]; then
  exec "\${real_tool}" "\$@"
fi

printf 'unsupported llvm-config wrapper arguments:' >&2
printf ' %s' "\$@" >&2
printf '\n' >&2
exit 1
EOF
  chmod +x "$wrapper_path"
}

write_target_runner_wrapper() {
  local wrapper_path="$1"
  local real_tool="$2"

  cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

exec ${POSTGRESQL_TARGET_RUNNER} "${real_tool}" "\$@"
EOF
  chmod +x "$wrapper_path"
}

llvm_sdk_has_runtime() {
  [[ "$TARGET_KIND" == "linux" ]] || return 1
  [[ -n "${POSTGRESQL_LLVM_ROOT:-}" ]] || return 1
  [[ -x "${LLVM_ROOT}/bin/clang" ]] || return 1
  [[ -d "${POSTGRESQL_LLVM_ROOT}/include/llvm" ]] || return 1
  compgen -G "${POSTGRESQL_LLVM_ROOT}/lib/libLLVM.so*" >/dev/null
}

write_windres_wrapper() {
  local wrapper_path="$1"
  local real_windres="$2"

  cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

exec "${real_windres}" \
  --target="${TARGET_TRIPLE}" \
  -I"${SYSROOT}/usr/${TARGET_TRIPLE}/include" \
  -I"${TARGET_ROOT}/include" \
  "\$@"
EOF
  chmod +x "$wrapper_path"
}

write_meson_cross_file() {
  render_template "${TEMPLATE_DIR}/meson-cross.ini.in" "$MESON_CROSS_FILE" \
    "CC=${CC}" \
    "CXX=${CXX}" \
    "AR=${AR}" \
    "STRIP=${STRIP}" \
    "SYSROOT=${SYSROOT}" \
    "SDK_PREFIX=${SDK_PREFIX}" \
    "TARGET_TRIPLE=${TARGET_TRIPLE}" \
    "MESON_SYSTEM=${MESON_SYSTEM}" \
    "MESON_CPU_FAMILY=${MESON_CPU_FAMILY}" \
    "MESON_CPU=${MESON_CPU}" \
    "MESON_EXTRA_C_ARGS=${MESON_EXTRA_C_ARGS}" \
    "MESON_EXTRA_LINK_ARGS=${MESON_EXTRA_LINK_ARGS}"
}

write_runtime_wrapper() {
  local wrapper_path="$1"
  local real_tool="$2"
  local extra_exports="${3:-}"

  cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

export LD_LIBRARY_PATH="${SDK_PREFIX}/lib:\${LD_LIBRARY_PATH:-}"
${extra_exports}
if [[ -n "${POSTGRESQL_TARGET_RUNNER}" ]]; then
  exec ${POSTGRESQL_TARGET_RUNNER} "${real_tool}" "\$@"
fi
exec "${real_tool}" "\$@"
EOF
  chmod +x "$wrapper_path"
}

write_mingw_perl_config_wrapper() {
  local wrapper_path="$1"
  local perl_archlib_dir="${PERL_ARCHLIB_DIR:-${SDK_PREFIX}/lib}"
  local perl_privlib_dir="${PERL_PRIVLIB_DIR:-${SDK_PREFIX}/lib}"
  local perl_core_dir="${PERL_CORE_DIR:-${perl_archlib_dir}/CORE}"

  cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

sdk_prefix="${SDK_PREFIX}"
perl_archlib_dir="${perl_archlib_dir}"
perl_privlib_dir="${perl_privlib_dir}"
perl_core_dir="${perl_core_dir}"

case "\${1:-}" in
  -v)
    printf '%s\n' 'This is perl 5, version 42, subversion 2 (v5.42.2) built for MSWin32-x64-multi-thread'
    exit 0
    ;;
esac

if [[ "\${1:-}" == "-MConfig" && "\${2:-}" == "-e" ]]; then
  case "\${3:-}" in
    *'Config{archlibexp}'*)
      printf '%s' "\${perl_archlib_dir}"
      exit 0
      ;;
    *'Config{privlibexp}'*)
      printf '%s' "\${perl_privlib_dir}"
      exit 0
      ;;
    *'Config{useshrplib}'*)
      printf '%s' "true"
      exit 0
      ;;
    *'Config{ccflags}'*'foreach'*)
      printf '%s ' "-DWIN32" "-DWIN64" "-DPERL_TEXTMODE_SCRIPTS" "-DMULTIPLICITY" "-DPERL_IMPLICIT_SYS" "-DUSE_PERLIO"
      exit 0
      ;;
    *'Config{ccflags}'*)
      # Let PostgreSQL's configure select the C standard (C11 for v19).
      printf '%s' "-DWIN32 -DWIN64 -DPERL_TEXTMODE_SCRIPTS -DMULTIPLICITY -DPERL_IMPLICIT_SYS -DUSE_PERLIO -D__USE_MINGW_ANSI_STDIO -fwrapv -fno-strict-aliasing -mms-bitfields"
      exit 0
      ;;
    *'Config{ccdlflags}'*|*'Config{ldflags}'*)
      exit 0
      ;;
  esac
fi

if [[ "\${1:-}" == "-MExtUtils::Embed" && "\${2:-}" == "-e" && "\${3:-}" == *"ldopts"* ]]; then
  printf '%s' "-L\${perl_core_dir} -lperl542"
  exit 0
fi

# PostgreSQL also uses PERL to run build-time generator scripts.  Those
# scripts are architecture-neutral, so run them with the container Perl after
# answering the target Config queries above.
exec /usr/bin/perl "\$@"
EOF
  chmod +x "$wrapper_path"
}

write_mingw_python_config_wrapper() {
  local wrapper_path="$1"

  cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

sdk_prefix="${SDK_PREFIX}"

if [[ "\${1:-}" == "-c" ]]; then
  code="\${2:-}"
  case "\$code" in
    *'import sys; print(sys.version)'*)
      printf '%s\n' "3.14.5 (main, Jan 01 2026, 00:00:00) [Clang 18.1.8]"
      exit 0
      ;;
    *'import sysconfig'*'get_config_vars('*"'LIBPL'"*|*'import sysconfig'*"get_config_vars('LIBPL')"*)
      printf '%s\n' "\${sdk_prefix}/lib/python3.14/config-3.14"
      exit 0
      ;;
    *"print('-I' + sysconfig.get_config_var('INCLUDEPY'))"*)
      printf '%s\n' "-I\${sdk_prefix}/include/python3.14"
      exit 0
      ;;
    *'get_config_var('*"'INCLUDEPY'"*|*"get_config_var('INCLUDEPY')"*)
      printf '%s\n' "\${sdk_prefix}/include/python3.14"
      exit 0
      ;;
    *'get_config_vars('*"'LIBDIR'"*|*"get_config_vars('LIBDIR')"*)
      printf '%s\n' "\${sdk_prefix}/bin"
      exit 0
      ;;
    *'get_config_vars('*"'LDLIBRARY'"*|*"get_config_vars('LDLIBRARY')"*)
      printf '%s\n' "libpython3.14.dll"
      exit 0
      ;;
    *'get_config_vars('*"'LDVERSION'"*|*"get_config_vars('LDVERSION')"*)
      printf '%s\n' "3.14"
      exit 0
      ;;
    *'get_config_vars('*"'VERSION'"*|*"get_config_vars('VERSION')"*)
      printf '%s\n' "3.14"
      exit 0
      ;;
    *'get_config_vars('*"'LIBS','LIBC','LIBM','BASEMODLIBS'"*|*"get_config_vars('LIBS','LIBC','LIBM','BASEMODLIBS')"*)
      printf '%s\n' "-lversion -lshlwapi -lpathcch -lbcrypt"
      exit 0
      ;;
    'import sysconfig')
      exit 0
      ;;
  esac
fi

# Non-config invocations are build-time Python scripts.  Use host Python for
# those while keeping target sysconfig answers above.
exec /usr/bin/python3 "\$@"
EOF
  chmod +x "$wrapper_path"
}

rewrite_dependency_prefixes() {
  local installed_file=""

  while IFS= read -r -d '' installed_file; do
    case "$installed_file" in
      *.pc|*.cmake|*.la|*.m4|*.cfg|*.conf|*.txt|*.md|*.sh|*.h|*.hh|*.hpp|*/bin/*-config|*/bin/*_config|*/README.*)
        ;;
      *)
        continue
        ;;
    esac

    if grep -IqF "/opt/postgresql_dependencies" "$installed_file"; then
      sed -E -i \
        "s#/opt/postgresql_dependencies[^\"'[:space:]]*${TARGET_TRIPLE}#${SDK_PREFIX}#g" \
        "$installed_file"
    fi
  done < <(
    find "$SDK_PREFIX" -type f -print0 2>/dev/null
  )
}

remove_static_libraries() {
  find "${SDK_PREFIX}/lib" -type f -name '*.la' -delete
}

copy_llvm_runtime_libraries() {
  llvm_sdk_has_runtime || return 0

  local library_name=""
  local library_path=""

  mkdir -p "${SDK_PREFIX}/lib"
  for library_name in libLLVM.so* libc++.so* libc++abi.so* libunwind.so*; do
    while IFS= read -r library_path; do
      [[ -e "$library_path" ]] || continue
      cp -a "$library_path" "${SDK_PREFIX}/lib/"
    done < <(find "${POSTGRESQL_LLVM_ROOT}/lib" -maxdepth 1 -name "$library_name" -print 2>/dev/null | sort)
  done
}

install_mingw_pgxs_archives() {
  [[ "$TARGET_KIND" == "mingw" ]] || return 0

  install -d "${SDK_PREFIX}/lib"
  install -m 0644 "${POSTGRESQL_BUILD_DIR}/src/backend/libpostgres.a" "${SDK_PREFIX}/lib/libpostgres.a"
  install -m 0644 "${POSTGRESQL_BUILD_DIR}/src/common/libpgcommon.a" "${SDK_PREFIX}/lib/libpgcommon.a"
  install -m 0644 "${POSTGRESQL_BUILD_DIR}/src/port/libpgport.a" "${SDK_PREFIX}/lib/libpgport.a"
}

remove_postgresql_docs() {
  rm -rf "${SDK_PREFIX}/share/doc/postgresql" \
         "${SDK_PREFIX}/share/doc/postgresql-${POSTGRESQL_VERSION}" \
         "${SDK_PREFIX}/doc"
}

read_pgxs_makefile_var() {
  local var_name="$1"
  local makefile_global="${SDK_PREFIX}/lib/pgxs/src/Makefile.global"

  [[ -f "$makefile_global" ]] || return 0
  sed -n -E "s/^${var_name}[[:space:]]*=[[:space:]]*//p" "$makefile_global" | head -n 1
}

shell_single_quote() {
  local value="$1"

  printf "'"
  printf '%s' "$value" | sed "s/'/'\\\\''/g"
  printf "'"
}

install_relocatable_pg_config_wrapper() {
  local wrapper_path="${SDK_PREFIX}/bin/pg_config"
  local real_pg_config_path="${SDK_PREFIX}/bin/pg_config.real"
  local pg_config_exe_path="${SDK_PREFIX}/bin/pg_config.exe"
  local include_flags="-I${SDK_PREFIX}/include"
  local cflags_sl="-fPIC"
  local cc=""
  local cppflags=""
  local cflags=""
  local ldflags=""
  local ldflags_ex=""
  local ldflags_sl=""
  local libs=""
  local configure_args=""
  local q_build_prefix=""
  local q_cc=""
  local q_cppflags=""
  local q_cflags=""
  local q_cflags_sl=""
  local q_ldflags=""
  local q_ldflags_ex=""
  local q_ldflags_sl=""
  local q_libs=""
  local q_configure_args=""
  local q_target_triple=""

  if [[ "$TARGET_KIND" == "linux" ]]; then
    [[ -x "$wrapper_path" ]] || die "missing pg_config before wrapper install"
    if [[ ! -f "$real_pg_config_path" ]]; then
      mv "$wrapper_path" "$real_pg_config_path"
    fi
    include_flags+=" -I${SDK_PREFIX}/include/ncursesw -I${SDK_PREFIX}/include/libxml2"
  elif [[ "$TARGET_KIND" == "mingw" ]]; then
    [[ -x "$pg_config_exe_path" ]] || die "missing pg_config.exe before wrapper install"
    cflags_sl=""
    include_flags+=" -I${SDK_PREFIX}/include/libxml2"
  else
    die "unsupported TARGET_KIND for pg_config wrapper: ${TARGET_KIND}"
  fi

  cc="$(read_pgxs_makefile_var CC)"
  cppflags="$(read_pgxs_makefile_var CPPFLAGS)"
  cflags="$(read_pgxs_makefile_var CFLAGS)"
  ldflags="$(read_pgxs_makefile_var LDFLAGS)"
  ldflags_ex="$(read_pgxs_makefile_var LDFLAGS_EX)"
  ldflags_sl="$(read_pgxs_makefile_var LDFLAGS_SL)"
  libs="$(read_pgxs_makefile_var LIBS)"

  [[ -n "$cc" ]] || cc="$CC"
  [[ -n "$cppflags" ]] || cppflags="$COMMON_CPPFLAGS"
  [[ -n "$cflags" ]] || cflags="$COMMON_CFLAGS"
  [[ -n "$ldflags" ]] || ldflags="$COMMON_LDFLAGS"
  [[ -n "$ldflags_ex" ]] || ldflags_ex="$ldflags"
  [[ -n "$ldflags_sl" ]] || ldflags_sl="$ldflags"

  ldflags="$(printf '%s\n' "$ldflags" | sed 's/$(LDFLAGS_INTERNAL)//g')"
  ldflags_ex="$(printf '%s\n' "$ldflags_ex" | sed 's/$(LDFLAGS_INTERNAL)//g')"
  ldflags_sl="$(printf '%s\n' "$ldflags_sl" | sed 's/$(LDFLAGS_INTERNAL)//g')"

  if [[ "$cppflags" != *"-I${SDK_PREFIX}/include"* ]]; then
    cppflags="${cppflags} ${include_flags}"
  fi
  if [[ "$cflags" != *"-I${SDK_PREFIX}/include"* ]]; then
    cflags="${cflags} ${include_flags}"
  fi
  if [[ "$ldflags" != *"-L${SDK_PREFIX}/lib"* ]]; then
    ldflags="${ldflags} -L${SDK_PREFIX}/lib"
  fi
  if [[ "$ldflags_ex" != *"-L${SDK_PREFIX}/lib"* ]]; then
    ldflags_ex="${ldflags_ex} -L${SDK_PREFIX}/lib"
  fi
  if [[ "$ldflags_sl" != *"-L${SDK_PREFIX}/lib"* ]]; then
    ldflags_sl="${ldflags_sl} -L${SDK_PREFIX}/lib"
  fi

  if [[ "$TARGET_KIND" == "mingw" ]]; then
    configure_args="--prefix=${SDK_PREFIX} --host=${CONFIGURE_HOST_TRIPLE}"
  fi

  q_build_prefix="$(shell_single_quote "$SDK_PREFIX")"
  q_cc="$(shell_single_quote "$cc")"
  q_cppflags="$(shell_single_quote "$cppflags")"
  q_cflags="$(shell_single_quote "$cflags")"
  q_cflags_sl="$(shell_single_quote "$cflags_sl")"
  q_ldflags="$(shell_single_quote "$ldflags")"
  q_ldflags_ex="$(shell_single_quote "$ldflags_ex")"
  q_ldflags_sl="$(shell_single_quote "$ldflags_sl")"
  q_libs="$(shell_single_quote "$libs")"
  q_configure_args="$(shell_single_quote "$configure_args")"
  q_target_triple="$(shell_single_quote "$TARGET_TRIPLE")"

  cat >"$wrapper_path" <<EOF
#!/usr/bin/env bash
set -euo pipefail

script_dir="\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)"
prefix="\$(cd "\${script_dir}/.." && pwd)"
build_prefix=${q_build_prefix}
cc=${q_cc}
cppflags=${q_cppflags}
cflags=${q_cflags}
cflags_sl=${q_cflags_sl}
ldflags=${q_ldflags}
ldflags_ex=${q_ldflags_ex}
ldflags_sl=${q_ldflags_sl}
libs=${q_libs}
configure_args=${q_configure_args}
target_triple=${q_target_triple}

replace_build_prefix() {
  local value="\$1"
  value="\${value//\${build_prefix}/\${prefix}}"
  if [[ -n "\$target_triple" ]]; then
    value="\$(printf '%s\n' "\$value" | sed -E "s#/opt/[^[:space:]\"']+-\${target_triple}#\${prefix}#g")"
  fi
  printf '%s\n' "\$value"
}

if [[ "\$#" -eq 0 ]]; then
  set -- --help
fi

for option in "\$@"; do
  case "\$option" in
    --bindir) printf '%s\n' "\${prefix}/bin" ;;
    --docdir) printf '%s\n' "\${prefix}/share/doc" ;;
    --htmldir) printf '%s\n' "\${prefix}/share/doc" ;;
    --includedir) printf '%s\n' "\${prefix}/include" ;;
    --pkgincludedir) printf '%s\n' "\${prefix}/include" ;;
    --includedir-server) printf '%s\n' "\${prefix}/include/server" ;;
    --libdir) printf '%s\n' "\${prefix}/lib" ;;
    --pkglibdir) printf '%s\n' "\${prefix}/lib" ;;
    --localedir) printf '%s\n' "\${prefix}/share/locale" ;;
    --mandir) printf '%s\n' "\${prefix}/share/man" ;;
    --sharedir) printf '%s\n' "\${prefix}/share" ;;
    --sysconfdir) printf '%s\n' "\${prefix}/etc" ;;
    --pgxs) printf '%s\n' "\${prefix}/lib/pgxs/src/makefiles/pgxs.mk" ;;
    --cc) replace_build_prefix "\$cc" ;;
    --cppflags) replace_build_prefix "\$cppflags" ;;
    --cflags) replace_build_prefix "\$cflags" ;;
    --cflags_sl) replace_build_prefix "\$cflags_sl" ;;
    --ldflags) replace_build_prefix "\$ldflags" ;;
    --ldflags_ex) replace_build_prefix "\$ldflags_ex" ;;
    --ldflags_sl) replace_build_prefix "\$ldflags_sl" ;;
    --libs) replace_build_prefix "\$libs" ;;
    --version) printf '%s\n' "PostgreSQL ${POSTGRESQL_VERSION}" ;;
    --configure) replace_build_prefix "\$configure_args" ;;
    --help)
      cat <<'HELP'
Usage: pg_config [OPTION]
Relocatable PostgreSQL package metadata wrapper.
HELP
      ;;
    *)
      echo "pg_config wrapper: unsupported option: \${option}" >&2
      exit 1
      ;;
  esac
done
EOF
  chmod +x "$wrapper_path"
}

postgresql_archive_url() {
  printf '%s\n' "${POSTGRESQL_ARCHIVE_URL:-https://ftp.postgresql.org/pub/source/v${POSTGRESQL_VERSION}/${POSTGRESQL_ARCHIVE_NAME}}"
}

find_runtime_executable() {
  local tool_name="$1"

  if [[ -x "${SDK_PREFIX}/bin/${tool_name}${EXEEXT}" ]]; then
    printf '%s\n' "${SDK_PREFIX}/bin/${tool_name}${EXEEXT}"
    return 0
  fi
  if [[ -x "${SDK_PREFIX}/bin/${tool_name}" ]]; then
    printf '%s\n' "${SDK_PREFIX}/bin/${tool_name}"
    return 0
  fi

  return 1
}

detect_optional_language_support() {
  ENABLE_PERL=0
  ENABLE_PYTHON=0
  ENABLE_TCL=0
  PERL_PRIVLIB_DIR=""
  PERL_ARCHLIB_DIR=""
  PERL_CORE_DIR=""
  PERL_PREFIX_DIR=""
  PERL_BIN=""
  PERL_CONFIG_QUERY_BIN=""
  PYTHON_PREFIX_DIR=""
  PYTHON_INCLUDE_DIR=""
  PYTHON_BIN=""
  PYTHON_CONFIG_QUERY_BIN=""
  TCLSH_BIN=""
  TCL_CONFIG_QUERY_BIN=""

  if PERL_BIN="$(find_runtime_executable perl 2>/dev/null)"; then
    ENABLE_PERL=1
    if [[ -d "${SDK_PREFIX}/lib" ]]; then
      PERL_ARCHLIB_DIR="$(
        find "${SDK_PREFIX}/lib" -path '*/Config_heavy.pl' -type f -print 2>/dev/null \
          | sort \
          | head -n 1
      )"
      if [[ -n "${PERL_ARCHLIB_DIR}" ]]; then
        PERL_ARCHLIB_DIR="$(dirname "${PERL_ARCHLIB_DIR}")"
        PERL_PRIVLIB_DIR="$(dirname "${PERL_ARCHLIB_DIR}")"
        if [[ -d "${PERL_ARCHLIB_DIR}/CORE" ]]; then
          PERL_CORE_DIR="${PERL_ARCHLIB_DIR}/CORE"
        fi
      fi
    fi
  fi

  if PYTHON_BIN="$(find_runtime_executable python3 2>/dev/null)"; then
    ENABLE_PYTHON=1
  elif PYTHON_BIN="$(find_runtime_executable python 2>/dev/null)"; then
    ENABLE_PYTHON=1
  else
    PYTHON_BIN="$(find "${SDK_PREFIX}/bin" -maxdepth 1 -type f \( -name 'python3.[0-9]*' -o -name 'python[0-9].[0-9]*' -o -name 'python3.[0-9]*.exe' -o -name 'python[0-9].[0-9]*.exe' \) | sort | head -n 1 || true)"
    if [[ -n "${PYTHON_BIN}" && -x "${PYTHON_BIN}" ]]; then
      ENABLE_PYTHON=1
    fi
  fi
  if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
    PYTHON_INCLUDE_DIR="$(
      find "${SDK_PREFIX}/include" -path '*/Python.h' -type f -print 2>/dev/null \
        | sort \
        | head -n 1
    )"
    if [[ -n "$PYTHON_INCLUDE_DIR" ]]; then
      PYTHON_INCLUDE_DIR="$(dirname "$PYTHON_INCLUDE_DIR")"
    fi
  fi

  if TCLSH_BIN="$(find_runtime_executable tclsh 2>/dev/null)"; then
    ENABLE_TCL=1
  else
    TCLSH_BIN="$(find "${SDK_PREFIX}/bin" -maxdepth 1 -type f \( -name 'tclsh*' -o -name 'tclsh*.exe' \) | sort | head -n 1 || true)"
    if [[ -n "${TCLSH_BIN}" && -x "${TCLSH_BIN}" ]]; then
      ENABLE_TCL=1
    fi
  fi

  PERL_CONFIG_QUERY_BIN="$PERL_BIN"
  PYTHON_CONFIG_QUERY_BIN="$PYTHON_BIN"
  TCL_CONFIG_QUERY_BIN="$TCLSH_BIN"

  if [[ "$TARGET_KIND" == "mingw" ]]; then
    if [[ "$ENABLE_PERL" -eq 1 ]]; then
      PERL_CONFIG_QUERY_BIN="${BUILD_TOOLS}/mingw-perl-config"
      write_mingw_perl_config_wrapper "$PERL_CONFIG_QUERY_BIN"
      PERL_PREFIX_DIR="$SDK_PREFIX"
    fi
    if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
      PYTHON_CONFIG_QUERY_BIN="${BUILD_TOOLS}/mingw-python-config"
      write_mingw_python_config_wrapper "$PYTHON_CONFIG_QUERY_BIN"
      PYTHON_PREFIX_DIR="$SDK_PREFIX"
    fi
  fi

  if [[ -n "$POSTGRESQL_TARGET_RUNNER" ]]; then
    if [[ "$ENABLE_PERL" -eq 1 ]]; then
      PERL_CONFIG_QUERY_BIN="${BUILD_TOOLS}/target-perl-config"
      write_target_runner_wrapper "$PERL_CONFIG_QUERY_BIN" "$PERL_BIN"
      if [[ -n "$PERL_ARCHLIB_DIR" && -n "$PERL_PRIVLIB_DIR" ]]; then
        PERL_PREFIX_DIR="$(
          PERL5LIB="${PERL_ARCHLIB_DIR}:${PERL_PRIVLIB_DIR}" \
            "$PERL_CONFIG_QUERY_BIN" -MConfig -e 'print $Config{prefix}' 2>/dev/null || true
        )"
      elif [[ -n "$PERL_ARCHLIB_DIR" ]]; then
        PERL_PREFIX_DIR="$(dirname "$(dirname "$PERL_ARCHLIB_DIR")")"
      fi
    fi

    if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
      PYTHON_CONFIG_QUERY_BIN="${BUILD_TOOLS}/target-python-config"
      write_target_runner_wrapper "$PYTHON_CONFIG_QUERY_BIN" "$PYTHON_BIN"
      PYTHON_PREFIX_DIR="$("$PYTHON_CONFIG_QUERY_BIN" -c 'import sys; print(sys.base_prefix)' 2>/dev/null || true)"
      if [[ -z "$PYTHON_PREFIX_DIR" || "$PYTHON_PREFIX_DIR" == "$SDK_PREFIX" ]]; then
        PYTHON_PREFIX_DIR="$("$PYTHON_CONFIG_QUERY_BIN" -c 'import sysconfig; print((sysconfig.get_config_var("INCLUDEPY") or "").rsplit("/include/", 1)[0])' 2>/dev/null || true)"
      fi
    fi

    if [[ "$ENABLE_TCL" -eq 1 ]]; then
      TCL_CONFIG_QUERY_BIN="${BUILD_TOOLS}/target-tclsh-config"
      write_target_runner_wrapper "$TCL_CONFIG_QUERY_BIN" "$TCLSH_BIN"
    fi
  else
    if [[ "$ENABLE_PERL" -eq 1 && -n "$PERL_ARCHLIB_DIR" && -n "$PERL_PRIVLIB_DIR" ]]; then
      PERL_PREFIX_DIR="$(
        PERL5LIB="${PERL_ARCHLIB_DIR}:${PERL_PRIVLIB_DIR}" \
          "$PERL_CONFIG_QUERY_BIN" -MConfig -e 'print $Config{prefix}' 2>/dev/null || true
      )"
    elif [[ "$ENABLE_PERL" -eq 1 && -n "$PERL_ARCHLIB_DIR" ]]; then
      PERL_PREFIX_DIR="$(dirname "$(dirname "$PERL_ARCHLIB_DIR")")"
    fi

    if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
      PYTHON_PREFIX_DIR="$("$PYTHON_CONFIG_QUERY_BIN" -c 'import sys; print(sys.base_prefix)' 2>/dev/null || true)"
      if [[ -z "$PYTHON_PREFIX_DIR" || "$PYTHON_PREFIX_DIR" == "$SDK_PREFIX" ]]; then
        PYTHON_PREFIX_DIR="$("$PYTHON_CONFIG_QUERY_BIN" -c 'import sysconfig; print((sysconfig.get_config_var("INCLUDEPY") or "").rsplit("/include/", 1)[0])' 2>/dev/null || true)"
      fi
    fi
  fi

  if [[ "$ENABLE_PYTHON" -eq 1 && ( -z "$PYTHON_PREFIX_DIR" || "$PYTHON_PREFIX_DIR" == "$SDK_PREFIX" ) ]]; then
    local python_pc=""
    python_pc="$(
      find "${SDK_PREFIX}/lib/pkgconfig" -maxdepth 1 -type f -name 'python-*.pc' ! -name '*-embed.pc' -print 2>/dev/null \
        | sort \
        | head -n 1
    )"
    if [[ -n "$python_pc" ]]; then
      PYTHON_PREFIX_DIR="$(sed -n 's/^prefix=//p' "$python_pc" | head -n 1)"
    fi
  fi

  if [[ "$TARGET_KIND" == "mingw" ]]; then
    if [[ "$ENABLE_PERL" -eq 1 ]]; then
      log "Enabling PL/Perl for mingw64 builds with a config-query wrapper"
    fi
    if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
      log "Enabling PL/Python for mingw64 builds with a config-query wrapper"
    fi
  fi
}

ensure_perl_prefix_alias() {
  [[ "$ENABLE_PERL" -eq 1 ]] || return 0
  [[ -n "$PERL_PREFIX_DIR" ]] || return 0
  [[ "$PERL_PREFIX_DIR" == "$SDK_PREFIX" ]] && return 0
  [[ "$PERL_PREFIX_DIR" == /opt/* ]] || return 0

  if [[ ! -e "$PERL_PREFIX_DIR" ]]; then
    mkdir -p "$(dirname "$PERL_PREFIX_DIR")"
    ln -s "$SDK_PREFIX" "$PERL_PREFIX_DIR"
  fi
}

ensure_python_prefix_alias() {
  [[ "$ENABLE_PYTHON" -eq 1 ]] || return 0
  [[ -n "$PYTHON_PREFIX_DIR" ]] || return 0
  [[ "$PYTHON_PREFIX_DIR" == "$SDK_PREFIX" ]] && return 0
  [[ "$PYTHON_PREFIX_DIR" == /opt/* ]] || return 0

  if [[ ! -e "$PYTHON_PREFIX_DIR" ]]; then
    mkdir -p "$(dirname "$PYTHON_PREFIX_DIR")"
    ln -s "$SDK_PREFIX" "$PYTHON_PREFIX_DIR"
  fi
}

copy_system_tzdata_into_prefix() {
  [[ "$COPY_SYSTEM_TZDATA" -eq 1 ]] || return 0

  log "Copying system timezone database into package prefix"
  rm -rf "${SYSTEM_TZDATA_DIR}"
  mkdir -p "$(dirname "${SYSTEM_TZDATA_DIR}")"
  cp -a /usr/share/zoneinfo "${SYSTEM_TZDATA_DIR}"
}

prepare_meson_runtime_wrappers() {
  PERL_MESON_BIN=""
  PYTHON_MESON_BIN=""

  if [[ "$ENABLE_PERL" -eq 1 ]]; then
    PERL_MESON_BIN="${BUILD_TOOLS}/perl"
    write_runtime_wrapper \
      "$PERL_MESON_BIN" \
      "$PERL_BIN" \
      "export PERL5LIB=\"${PERL_ARCHLIB_DIR}:${PERL_PRIVLIB_DIR}\""
  fi

  if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
    PYTHON_MESON_BIN="${BUILD_TOOLS}/python3"
    write_runtime_wrapper \
      "$PYTHON_MESON_BIN" \
      "$PYTHON_BIN" \
      "export PYTHONHOME=\"${SDK_PREFIX}\""
    ln -sfn "$(basename "$PYTHON_MESON_BIN")" "${BUILD_TOOLS}/python"
  fi
}

build_postgresql_meson() {
  local meson_args=()
  local stage_dir="${POSTGRESQL_BUILD_DIR}/stage"

  detect_optional_language_support
  ensure_perl_prefix_alias
  ensure_python_prefix_alias
  rewrite_dependency_prefixes

  rm -rf "$POSTGRESQL_BUILD_DIR"
  mkdir -p "$POSTGRESQL_BUILD_DIR"

  write_meson_cross_file
  prepare_meson_runtime_wrappers

  meson_args=(
    --cross-file="$MESON_CROSS_FILE"
    --prefix="$SDK_PREFIX"
    --bindir=bin
    --libdir=lib
    --includedir=include
    --datadir=share
    --localedir=share/locale
    --sysconfdir=etc
    --buildtype=release
    --wrap-mode=nofallback
    -Ddocs=disabled
    -Ddocs_pdf=disabled
    -Dnls=disabled
    -Dtap_tests=disabled
    -Dbonjour=disabled
    -Dbsd_auth=disabled
    -Ddtrace=disabled
    -Dselinux=disabled
    -Dsystem_tzdata="${SYSTEM_TZDATA_DIR}"
  )

  case "$TARGET_KIND" in
    linux)
      meson_args+=(
        -Dicu=enabled
        -Dldap=enabled
        -Dssl=openssl
        -Dlibnuma=enabled
        -Dliburing=enabled
        -Dpam=enabled
        -Dlibxml=enabled
        -Dlibxslt=enabled
        -Dgssapi=enabled
        -Dzlib=enabled
        -Dreadline=enabled
        -Dlz4=enabled
        -Dzstd=enabled
        -Dsystemd=enabled
        -Duuid=e2fs
      )
      ;;
    mingw)
      meson_args+=(
        -Dicu=enabled
        -Dssl=openssl
        -Dlibxml=enabled
        -Dlibxslt=enabled
        -Dzlib=enabled
        -Dreadline=disabled
        -Dlz4=enabled
        -Dzstd=enabled
        -Duuid=none
      )
      ;;
    *)
      die "unsupported TARGET_KIND: ${TARGET_KIND}"
      ;;
  esac

  if llvm_sdk_has_runtime; then
    meson_args+=(-Dllvm=enabled)
  else
    meson_args+=(-Dllvm=disabled)
    if [[ "$TARGET_KIND" == "linux" ]]; then
      log "Target LLVM runtime not available for ${TARGET_TRIPLE}; building without JIT"
    fi
  fi

  if [[ "$ENABLE_PERL" -eq 1 ]]; then
    meson_args+=(-Dplperl=enabled -DPERL=perl)
  else
    meson_args+=(-Dplperl=disabled)
    log "Perl runtime prefix not found; building without PL/Perl"
  fi

  if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
    meson_args+=(-Dplpython=enabled -DPYTHON=python3)
  else
    meson_args+=(-Dplpython=disabled)
    log "Python runtime prefix not found; building without PL/Python"
  fi

  if [[ "$ENABLE_TCL" -eq 1 ]]; then
    meson_args+=(-Dpltcl=enabled -Dtcl_version=tcl)
  else
    meson_args+=(-Dpltcl=disabled)
    log "Tcl runtime prefix not found; building without PL/Tcl"
  fi

  log "Configuring PostgreSQL ${POSTGRESQL_VERSION} with Meson for ${TARGET_TRIPLE}"
  (
    cd /work
    export PATH="${BUILD_TOOLS}:${LLVM_ROOT}/bin:${SDK_PREFIX}/bin:${PATH}"
    export LD_LIBRARY_PATH="${SDK_PREFIX}/lib:${LD_LIBRARY_PATH:-}"
    export PKG_CONFIG_PATH="${SDK_PREFIX}/lib/pkgconfig:${SDK_PREFIX}/share/pkgconfig"
    export PKG_CONFIG_LIBDIR="${SDK_PREFIX}/lib/pkgconfig:${SDK_PREFIX}/share/pkgconfig"
    export PKG_CONFIG_SYSROOT_DIR=
    export LLVM_CONFIG="$LLVM_CONFIG_QUERY_BIN"

    meson setup "$POSTGRESQL_BUILD_DIR" "$POSTGRESQL_SOURCE_DIR" "${meson_args[@]}"
    meson compile -C "$POSTGRESQL_BUILD_DIR" -j "$JOBS"
    DESTDIR="$stage_dir" meson install -C "$POSTGRESQL_BUILD_DIR"
  )

  cp -a "${stage_dir}${SDK_PREFIX}/." "$SDK_PREFIX/"
}

build_postgresql_host_zic() {
  local host_build_dir="${BUILD_DIR}/postgresql-host-zic-build"
  local host_zic_path="${POSTGRESQL_BUILD_DIR}/src/timezone/zic-host"
  local host_configure_args=(
    --without-icu
    --without-ldap
    --without-pam
    --without-libxml
    --without-libxslt
    --without-gssapi
    --without-zlib
    --without-readline
    --without-lz4
    --without-zstd
    --without-perl
    --without-python
    --without-tcl
  )

  rm -rf "$host_build_dir"
  mkdir -p "$host_build_dir"

  (
    cd "$host_build_dir"
    env \
      PATH="${LLVM_ROOT}/bin:${PATH}" \
      CC="${LLVM_ROOT}/bin/clang" \
      CXX="${LLVM_ROOT}/bin/clang++" \
      CPP="${LLVM_ROOT}/bin/clang -E" \
      AR="${LLVM_ROOT}/bin/llvm-ar" \
      RANLIB="${LLVM_ROOT}/bin/llvm-ranlib" \
      "${POSTGRESQL_SOURCE_DIR}/configure" \
      "${host_configure_args[@]}"
    make -j "$JOBS" -C src/timezone zic
  )

  install -m 755 "${host_build_dir}/src/timezone/zic" "$host_zic_path"
}

build_postgresql_configure() {
  local configure_args=()
  local configure_env=()
  local configure_cppflags=""
  local make_target="world-bin"

  detect_optional_language_support
  ensure_perl_prefix_alias
  ensure_python_prefix_alias
  rewrite_dependency_prefixes

  rm -rf "$POSTGRESQL_BUILD_DIR"
  mkdir -p "$POSTGRESQL_BUILD_DIR"

  configure_args=(
    --build="$CONFIGURE_BUILD_TRIPLE"
    --host="$CONFIGURE_HOST_TRIPLE"
    --prefix="$SDK_PREFIX"
  )

  case "$TARGET_KIND" in
    linux)
      configure_args+=(
        --with-system-tzdata="${SYSTEM_TZDATA_DIR}"
        --with-icu
        --with-ldap
        --with-openssl
        --with-libnuma
        --with-liburing
        --with-pam
        --with-libxml
        --with-libxslt
        --with-gssapi
        --with-zlib
        --with-readline
        --with-lz4
        --with-zstd
        --with-systemd
        --with-uuid=e2fs
      )
      ;;
    mingw)
      configure_args+=(
        --with-system-tzdata="${SYSTEM_TZDATA_DIR}"
        --with-icu
        --with-openssl
        --with-libxml
        --with-libxslt
        --with-zlib
        --with-readline
        --with-lz4
        --with-zstd
      )
      ;;
    *)
      die "unsupported TARGET_KIND: ${TARGET_KIND}"
      ;;
  esac

  if llvm_sdk_has_runtime; then
    configure_args+=(--with-llvm)
  elif [[ "$TARGET_KIND" == "linux" ]]; then
    log "Target LLVM runtime not available for ${TARGET_TRIPLE}; building without JIT"
  fi

  if [[ "$ENABLE_PERL" -eq 1 ]]; then
    configure_args+=(--with-perl)
  else
    log "Perl runtime prefix not found; building without PL/Perl"
  fi

  if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
    configure_args+=(--with-python)
  else
    log "Python runtime prefix not found; building without PL/Python"
  fi

  if [[ "$ENABLE_TCL" -eq 1 ]]; then
      configure_args+=(--with-tcl)
      if [[ -f "${SDK_PREFIX}/lib/tclConfig.sh" ]]; then
        configure_args+=(--with-tclconfig="${SDK_PREFIX}/lib")
      fi
  else
    log "Tcl runtime prefix not found; building without PL/Tcl"
  fi

  log "Configuring PostgreSQL ${POSTGRESQL_VERSION} for ${TARGET_TRIPLE}"
  (
    cd "$POSTGRESQL_BUILD_DIR"
    export PATH="${BUILD_TOOLS}:${LLVM_ROOT}/bin:${SDK_PREFIX}/bin:${PATH}"
    export LD_LIBRARY_PATH="${SDK_PREFIX}/lib:${LD_LIBRARY_PATH:-}"

    configure_cppflags="$COMMON_CPPFLAGS ${CPPFLAGS:-}"
    configure_env=(
      CC="$CC"
      CXX="$CXX"
      CPP="$CC -E"
      AR="$AR"
      RANLIB="$RANLIB"
      STRIP="$STRIP"
      NM="$NM"
      LLVM_CONFIG="$LLVM_CONFIG_QUERY_BIN"
      CLANG="${LLVM_ROOT}/bin/clang"
      WINDRES="${WINDRES:-}"
      PKG_CONFIG="${PKG_CONFIG:-pkg-config}"
      PKG_CONFIG_PATH="${SDK_PREFIX}/lib/pkgconfig:${SDK_PREFIX}/share/pkgconfig"
      PKG_CONFIG_LIBDIR="${SDK_PREFIX}/lib/pkgconfig:${SDK_PREFIX}/share/pkgconfig"
      PKG_CONFIG_SYSROOT_DIR=
      CPPFLAGS="$configure_cppflags"
      CFLAGS="$COMMON_CFLAGS ${CFLAGS:-}"
      CXXFLAGS="$COMMON_CXXFLAGS ${CXXFLAGS:-}"
      LDFLAGS="$COMMON_LDFLAGS ${LDFLAGS:-}"
      LIBS="${COMMON_LIBS:-} ${LIBS:-}"
    )
    if [[ "$TARGET_KIND" == "linux" ]]; then
      configure_env+=(LDFLAGS_EX_BE="-Wl,--export-dynamic")
    fi
    if [[ "$ENABLE_PERL" -eq 1 ]]; then
      configure_env+=(PERL="$PERL_CONFIG_QUERY_BIN")
      if [[ -n "$PERL_ARCHLIB_DIR" && -n "$PERL_PRIVLIB_DIR" ]]; then
        configure_env+=(PERL5LIB="${PERL_ARCHLIB_DIR}:${PERL_PRIVLIB_DIR}")
      fi
    fi
    if [[ "$ENABLE_PYTHON" -eq 1 ]]; then
      configure_env+=(PYTHON="$PYTHON_CONFIG_QUERY_BIN")
    fi
    if [[ "$ENABLE_TCL" -eq 1 ]]; then
      configure_env+=(TCLSH="$TCL_CONFIG_QUERY_BIN")
    fi

    env "${configure_env[@]}" \
      "${POSTGRESQL_SOURCE_DIR}/configure" \
      "${configure_args[@]}"

    log "Building PostgreSQL ${POSTGRESQL_VERSION}"
    make -j "$JOBS" "$make_target"
    make install-"$make_target"

    if [[ "$TARGET_KIND" == "mingw" ]]; then
      log "Building zic.exe for host-side timezone packaging"
      make -C src/timezone zic
      log "Building native zic host tool for timezone packaging"
      build_postgresql_host_zic
    fi
  )
}

validate_postgresql() {
  local psql_bin="${SDK_PREFIX}/bin/psql${EXEEXT}"
  local postgres_bin="${SDK_PREFIX}/bin/postgres${EXEEXT}"
  local pg_config_bin="${SDK_PREFIX}/bin/pg_config${EXEEXT}"
  local pg_config_wrapper="${SDK_PREFIX}/bin/pg_config"
  local runner_command=""

  [[ -x "$psql_bin" ]] || die "missing psql binary"
  [[ -x "$postgres_bin" ]] || die "missing postgres binary"
  [[ -x "$pg_config_bin" ]] || die "missing pg_config"
  [[ -x "$pg_config_wrapper" ]] || die "missing pg_config wrapper"
  "$pg_config_wrapper" --includedir >/dev/null

  case "$TARGET_KIND:$ARCH" in
    linux:x86_64)
      log "Running x86_64 PostgreSQL smoke test"
      LD_LIBRARY_PATH="${SDK_PREFIX}/lib:${LD_LIBRARY_PATH:-}" \
        "$psql_bin" --version
      LD_LIBRARY_PATH="${SDK_PREFIX}/lib:${LD_LIBRARY_PATH:-}" \
        "$pg_config_bin" --configure
      ;;
    linux:*)
      if [[ -n "$POSTGRESQL_TARGET_RUNNER" ]]; then
        log "Running ${TARGET_TRIPLE} PostgreSQL smoke test via target runner"
        runner_command="LD_LIBRARY_PATH='${SDK_PREFIX}/lib:${SYSROOT}/lib:${SYSROOT}/usr/lib:${SYSROOT}/lib64:${SYSROOT}/usr/lib64:${LD_LIBRARY_PATH:-}' ${POSTGRESQL_TARGET_RUNNER}"
        eval "${runner_command} \"${psql_bin}\" --version"
        "$pg_config_bin" --configure
      else
        log "Target runner not configured; skipping runtime smoke test for ${TARGET_TRIPLE}"
      fi
      ;;
    mingw:*)
      log "Windows PostgreSQL binaries built; skipping runtime smoke test inside Linux container"
      ;;
  esac
}

ARCH="${ARCH:-}"
TARGET_KIND="${TARGET_KIND:-linux}"
TARGET_TRIPLE="${TARGET_TRIPLE:-}"
LLVM_VERSION="${LLVM_VERSION:-18.1.8}"
POSTGRESQL_VERSION="${POSTGRESQL_VERSION:-18.4}"
POSTGRESQL_TARGET_RUNNER="${POSTGRESQL_TARGET_RUNNER:-}"
POSTGRESQL_ENABLE_LLVM_JIT="${POSTGRESQL_ENABLE_LLVM_JIT:-1}"
POSTGRESQL_LLVM_ROOT="${POSTGRESQL_LLVM_ROOT:-}"
JOBS="${JOBS:-4}"
SDK_PREFIX="${SDK_PREFIX:-/opt/postgresql-${POSTGRESQL_VERSION}-${TARGET_TRIPLE}}"
CACHE_DIR="${CACHE_DIR:-/work/cache}"
BUILD_DIR="${BUILD_DIR:-/work/build}"
LLVM_ROOT="${LLVM_ROOT:-/opt/llvm-${LLVM_VERSION}}"
POSTGRESQL_ARCHIVE="${POSTGRESQL_ARCHIVE:-}"
POSTGRESQL_ARCHIVE_NAME="postgresql-${POSTGRESQL_VERSION}.tar.bz2"

[[ -n "$ARCH" ]] || die "ARCH is required"
[[ -n "$TARGET_TRIPLE" ]] || die "TARGET_TRIPLE is required"
[[ -d "$LLVM_ROOT" ]] || die "missing LLVM root: ${LLVM_ROOT}"
[[ -d "$SDK_PREFIX" ]] || die "missing dependency prefix: ${SDK_PREFIX}"
[[ -f "${SDK_PREFIX}/README.postgresql-dependencies" ]] || die "missing postgresql_dependencies marker in prefix"

require_command curl
require_command tar
require_command make
require_command meson
require_command patch
require_command pkg-config

case "$TARGET_KIND" in
  linux)
    MESON_SYSTEM="linux"
    MESON_CPU_FAMILY="$ARCH"
    MESON_CPU="$ARCH"
    SYSROOT="${SYSROOT:-/opt/sysroot/${TARGET_TRIPLE}}"
    TARGET_ROOT="$SYSROOT"
    CONFIGURE_HOST_TRIPLE="${CONFIGURE_HOST_TRIPLE:-$TARGET_TRIPLE}"
    EXEEXT=""
    SYSTEM_TZDATA_DIR="${SYSTEM_TZDATA_DIR:-/usr/share/zoneinfo}"
    COPY_SYSTEM_TZDATA=0
    ;;
  mingw)
    MESON_SYSTEM="windows"
    MESON_CPU_FAMILY="x86_64"
    MESON_CPU="x86_64"
    TARGET_ROOT="${TARGET_ROOT:-/opt/${TARGET_TRIPLE}}"
    SYSROOT="${SYSROOT:-${TARGET_ROOT}/sysroot}"
    CONFIGURE_HOST_TRIPLE="${CONFIGURE_HOST_TRIPLE:-x86_64-w64-mingw32}"
    EXEEXT=".exe"
    SYSTEM_TZDATA_DIR="${SYSTEM_TZDATA_DIR:-${SDK_PREFIX}/share/timezone}"
    COPY_SYSTEM_TZDATA=0
    ;;
  *)
    die "unsupported TARGET_KIND: ${TARGET_KIND}"
    ;;
esac
[[ -d "$SYSROOT" ]] || die "missing sysroot: ${SYSROOT}"

BUILD_TRIPLE="$("${LLVM_ROOT}/bin/clang" -dumpmachine 2>/dev/null || echo x86_64-unknown-linux-gnu)"
CONFIGURE_BUILD_TRIPLE="${CONFIGURE_BUILD_TRIPLE:-$BUILD_TRIPLE}"
if [[ "$CONFIGURE_BUILD_TRIPLE" == "$CONFIGURE_HOST_TRIPLE" ]]; then
  CONFIGURE_BUILD_TRIPLE="${ARCH}-postgresqlbuild-linux-gnu"
fi

BUILD_CC="${BUILD_CC:-${LLVM_ROOT}/bin/clang}"
CC="${CC:-${LLVM_ROOT}/bin/${TARGET_TRIPLE}-clang-gcc}"
CXX="${CXX:-${LLVM_ROOT}/bin/${TARGET_TRIPLE}-clang-g++}"
AR="${AR:-${LLVM_ROOT}/bin/${TARGET_TRIPLE}-ar}"
RANLIB="${RANLIB:-${LLVM_ROOT}/bin/${TARGET_TRIPLE}-ranlib}"
STRIP="${STRIP:-${LLVM_ROOT}/bin/${TARGET_TRIPLE}-strip}"
NM="${NM:-${LLVM_ROOT}/bin/${TARGET_TRIPLE}-nm}"
WINDRES="${WINDRES:-${LLVM_ROOT}/bin/llvm-windres}"

[[ -x "$AR" ]] || AR="${LLVM_ROOT}/bin/llvm-ar"
[[ -x "$RANLIB" ]] || RANLIB="${LLVM_ROOT}/bin/llvm-ranlib"
[[ -x "$STRIP" ]] || STRIP="${LLVM_ROOT}/bin/llvm-strip"
[[ -x "$NM" ]] || NM="${LLVM_ROOT}/bin/llvm-nm"
if [[ "$TARGET_KIND" == "mingw" && ! -x "$WINDRES" ]]; then
  WINDRES="$(command -v llvm-windres 2>/dev/null || true)"
fi
if [[ "$TARGET_KIND" == "mingw" && -z "$WINDRES" ]]; then
  die "missing windres tool for mingw build"
fi

POSTGRESQL_SOURCE_DIR="${BUILD_DIR}/postgresql-source"
POSTGRESQL_BUILD_DIR="${BUILD_DIR}/postgresql-build"
BUILD_TOOLS="${BUILD_DIR}/tools"
LLVM_CONFIG_QUERY_BIN="${BUILD_TOOLS}/llvm-config"
TEMPLATE_DIR="${TEMPLATE_DIR:-/work/mount_root/templates}"
PATCH_DIR="${PATCH_DIR:-/work/mount_root/patch}"

mkdir -p "$POSTGRESQL_SOURCE_DIR" "$POSTGRESQL_BUILD_DIR" "$BUILD_TOOLS"

if [[ "$POSTGRESQL_ENABLE_LLVM_JIT" == "1" && "$TARGET_KIND" == "linux" && -z "$POSTGRESQL_LLVM_ROOT" && "$ARCH" == "x86_64" ]]; then
  POSTGRESQL_LLVM_ROOT="$LLVM_ROOT"
fi

if [[ "$POSTGRESQL_ENABLE_LLVM_JIT" != "1" ]]; then
  POSTGRESQL_LLVM_ROOT=""
fi

if [[ "$TARGET_KIND" == "linux" && -n "$POSTGRESQL_LLVM_ROOT" ]]; then
  [[ -d "$POSTGRESQL_LLVM_ROOT" ]] || die "missing PostgreSQL LLVM root: ${POSTGRESQL_LLVM_ROOT}"
  write_llvm_config_wrapper "$LLVM_CONFIG_QUERY_BIN" "${LLVM_ROOT}/bin/llvm-config"
fi

if [[ ! -x "$CC" ]]; then
  write_clang_wrapper "${BUILD_TOOLS}/${TARGET_TRIPLE}-cc" "${LLVM_ROOT}/bin/clang"
  CC="${BUILD_TOOLS}/${TARGET_TRIPLE}-cc"
fi
if [[ ! -x "$CXX" ]]; then
  write_clang_wrapper "${BUILD_TOOLS}/${TARGET_TRIPLE}-cxx" "${LLVM_ROOT}/bin/clang++"
  CXX="${BUILD_TOOLS}/${TARGET_TRIPLE}-cxx"
fi
if [[ "$TARGET_KIND" == "mingw" ]]; then
  write_windres_wrapper "${BUILD_TOOLS}/${TARGET_TRIPLE}-windres" "$WINDRES"
  WINDRES="${BUILD_TOOLS}/${TARGET_TRIPLE}-windres"
fi

COMMON_CPPFLAGS="-I${SDK_PREFIX}/include -I${SDK_PREFIX}/include/ncursesw -I${SDK_PREFIX}/include/libxml2"
COMMON_CFLAGS="${COMMON_CFLAGS:-}"
COMMON_CXXFLAGS="${COMMON_CXXFLAGS:-}"
COMMON_LDFLAGS="-L${SDK_PREFIX}/lib"
if [[ "$TARGET_KIND" == "linux" ]]; then
  COMMON_LDFLAGS="${COMMON_LDFLAGS} -Wl,-rpath-link,${SDK_PREFIX}/lib -Wl,-rpath-link,${SYSROOT}/usr/lib -Wl,-rpath-link,${SYSROOT}/usr/lib64 -Wl,-rpath-link,${SYSROOT}/lib -Wl,-rpath-link,${SYSROOT}/lib64"
fi
COMMON_LIBS=""
MESON_EXTRA_C_ARGS=", '-I${SDK_PREFIX}/include/ncursesw', '-I${SDK_PREFIX}/include/libxml2'"
MESON_EXTRA_LINK_ARGS=""
if [[ "$TARGET_KIND" == "linux" ]]; then
  MESON_EXTRA_LINK_ARGS+=" , '-Wl,-rpath-link,${SDK_PREFIX}/lib'"
  MESON_EXTRA_LINK_ARGS+=" , '-Wl,-rpath-link,${SYSROOT}/usr/lib'"
  MESON_EXTRA_LINK_ARGS+=" , '-Wl,-rpath-link,${SYSROOT}/usr/lib64'"
  MESON_EXTRA_LINK_ARGS+=" , '-Wl,-rpath-link,${SYSROOT}/lib'"
  MESON_EXTRA_LINK_ARGS+=" , '-Wl,-rpath-link,${SYSROOT}/lib64'"
fi
MESON_CROSS_FILE="${BUILD_DIR}/postgresql-meson-cross.ini"

export PATH="${BUILD_TOOLS}:${PATH}"
export PKG_CONFIG_PATH="${SDK_PREFIX}/lib/pkgconfig:${SDK_PREFIX}/share/pkgconfig"
export PKG_CONFIG_LIBDIR="${SDK_PREFIX}/lib/pkgconfig:${SDK_PREFIX}/share/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR=

if [[ -z "$POSTGRESQL_ARCHIVE" ]]; then
  POSTGRESQL_ARCHIVE="${CACHE_DIR}/${POSTGRESQL_ARCHIVE_NAME}"
  download_archive "$(postgresql_archive_url)" "$POSTGRESQL_ARCHIVE_NAME"
fi
[[ -f "$POSTGRESQL_ARCHIVE" ]] || die "missing PostgreSQL archive: ${POSTGRESQL_ARCHIVE}"

extract_archive_source "$POSTGRESQL_SOURCE_DIR" "$POSTGRESQL_ARCHIVE" "configure"
if [[ "$TARGET_KIND" == "mingw" ]]; then
  apply_source_patch_once "${POSTGRESQL_SOURCE_DIR}" "${PATCH_DIR}/postgresql-mingw64-pgevent-exports.patch"
  apply_source_patch_once "${POSTGRESQL_SOURCE_DIR}" "${PATCH_DIR}/postgresql-mingw64-pltcl-importlib.patch"
  apply_source_patch_once "${POSTGRESQL_SOURCE_DIR}" "${PATCH_DIR}/postgresql-mingw64-posix-c-source-value.patch"
  apply_source_patch_once "${POSTGRESQL_SOURCE_DIR}" "${PATCH_DIR}/postgresql-mingw64-plpython-plperl-importlibs.patch"
  apply_source_patch_once "${POSTGRESQL_SOURCE_DIR}" "${PATCH_DIR}/postgresql-mingw64-pl-transform-importlibs.patch"
fi
if [[ "$TARGET_KIND" == "linux" ]]; then
  build_postgresql_meson
else
  build_postgresql_configure
fi
install_mingw_pgxs_archives
copy_system_tzdata_into_prefix
copy_llvm_runtime_libraries
remove_static_libraries
remove_postgresql_docs
rewrite_dependency_prefixes
install_relocatable_pg_config_wrapper
patch_linux_elf_rpaths "$SDK_PREFIX" "$TARGET_KIND"
validate_postgresql

render_template "${TEMPLATE_DIR}/README.postgresql.in" "${SDK_PREFIX}/README.postgresql" \
  "POSTGRESQL_VERSION=${POSTGRESQL_VERSION}" \
  "TARGET_TRIPLE=${TARGET_TRIPLE}" \
  "ENABLE_PERL=$([[ "$ENABLE_PERL" -eq 1 ]] && printf yes || printf no)" \
  "ENABLE_PYTHON=$([[ "$ENABLE_PYTHON" -eq 1 ]] && printf yes || printf no)" \
  "ENABLE_TCL=$([[ "$ENABLE_TCL" -eq 1 ]] && printf yes || printf no)"

log "PostgreSQL ready: ${SDK_PREFIX}"
