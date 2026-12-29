#!/usr/bin/env bash
# =============================================================================
# build_appimage.sh — Erstellt ein AppImage des PIPELINE CONTROLLER
#
# Enthält: Node.js Runtime, node_modules (inkl. gst-kit),
#          GStreamer 1.22 Plugins, alle .so-Abhängigkeiten
#
# Voraussetzung: sudo apt-get install -y patchelf
# =============================================================================
set -euo pipefail

# ── Konfiguration ─────────────────────────────────────────────────────────────
APPNAME="PipelineController"
ARCH="x86_64"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PARENT_DIR="$(dirname "${SCRIPT_DIR}")"

# ── Versionierung ─────────────────────────────────────────────────────────────
# Priorität: APPVER env-var → Session-Lock → auto-increment aus package.json
# Session-Lock: wenn eine andere Build-Script-Instanz in <1h die Version schon
# erhöht hat, wird dieselbe Version verwendet (kein doppelter Increment).
_PKG_JSON="${SCRIPT_DIR}/package.json"
_VER_LOCK="${SCRIPT_DIR}/.build-session-version"
if [[ -n "${APPVER:-}" ]]; then
    : # Explicit override — use as-is
elif [[ -f "${_VER_LOCK}" ]] && [[ $(( $(date +%s) - $(stat -c %Y "${_VER_LOCK}") )) -lt 3600 ]]; then
    APPVER="$(cat "${_VER_LOCK}")"
    echo "[build] Session-Version wiederverwendet: ${APPVER}"
else
    _cur="$(node -p "require('${_PKG_JSON}').version" 2>/dev/null || echo "1.0.0")"
    IFS='.' read -r _maj _min _pat <<< "$_cur"
    APPVER="${_maj}.${_min}.$(( _pat + 1 ))"
    node -e "
      const fs=require('fs'), p=JSON.parse(fs.readFileSync('${_PKG_JSON}','utf8'));
      p.version='${APPVER}';
      fs.writeFileSync('${_PKG_JSON}',JSON.stringify(p,null,2)+'\n');
    "
    echo "$APPVER" > "${_VER_LOCK}"
    echo "[build] Version erhöht: ${_cur} → ${APPVER}"
fi

# Releases-Verzeichnis (git-ignoriert; Artefakte werden via GitHub Releases verteilt)
RELEASES_DIR="${SCRIPT_DIR}/releases"
mkdir -p "${RELEASES_DIR}"

# Build artefacts live OUTSIDE the project directory
BUILD_DIR="${PARENT_DIR}/build_appimage_tmp"
APPDIR="${BUILD_DIR}/AppDir"
# Tools are cached persistently (survive between builds)
TOOLS_DIR="${PARENT_DIR}/.pipeline-build-tools"

# Node.js
# Gepinnte LTS-Version (Brotli-Decoder-CVE-2026-111497; Node 25 ist EOL und bekommt keinen Fix).
# Überschreibbar per NODE_BIN=...; kein Fallback auf das PATH-Node, das ungepatcht sein kann.
NODE_BIN="${NODE_BIN:-/home/infantilo/.config/nvm/versions/node/v24.22.1/bin/node}"
[[ -x "$NODE_BIN" ]] || { echo "FEHLER: Node nicht gefunden: ${NODE_BIN}" >&2; exit 1; }
NODE_DIR="$(dirname "$NODE_BIN")"

# node_modules
if   [[ -d "${SCRIPT_DIR}/node_modules" ]];   then NODE_MODULES_SRC="${SCRIPT_DIR}/node_modules"
elif [[ -d "/home/infantilo/node_modules" ]];  then NODE_MODULES_SRC="/home/infantilo/node_modules"
else echo "FEHLER: node_modules nicht gefunden!" >&2; exit 1; fi

# ── Ziel-ABI-Quelle (Glibc/ld-Kompatibilität) ─────────────────────────────────
# Build-Host (z.B. Debian 12, glibc 2.36) ist NEUER als das Ziel-System
# (Ubuntu 22.04, glibc 2.35). Mit libc/pthread/etc. bewusst ausgeschlossen
# (siehe copy_libs) lädt das AppImage diese vom Zielsystem — bundlete .so-Dateien,
# die gegen eine neuere Glibc gelinkt wurden, brechen dort mit "Symbol/Version
# nicht gefunden" (äußert sich oft wie "Lib fehlt"). Fix: GStreamer/ffmpeg/libstdc++
# aus einem extrahierten Ubuntu-22.04-Paketbaum holen statt vom Build-Host.
# Baum erzeugen: siehe scripts/build_jammy_pkgroot.sh
JAMMY_ROOT="${JAMMY_ROOT:-/opt/jammy-apt/extracted}"
if [[ -d "$JAMMY_ROOT" ]]; then
    echo "[build] Ziel-ABI-Quelle: ${JAMMY_ROOT} (Ubuntu 22.04 Pakete)"
    GST_PLUGIN_SRC="${JAMMY_ROOT}/usr/lib/x86_64-linux-gnu/gstreamer-1.0"
    GST_LIB_SRC="${JAMMY_ROOT}/usr/lib/x86_64-linux-gnu"
    GST_SCANNER_SRC="${JAMMY_ROOT}/usr/lib/x86_64-linux-gnu/gstreamer1.0/gstreamer-1.0/gst-plugin-scanner"
    FFMPEG_SRC="${JAMMY_ROOT}/usr/bin/ffmpeg"
    FFPROBE_SRC="${JAMMY_ROOT}/usr/bin/ffprobe"
else
    echo "[WARN]  JAMMY_ROOT (${JAMMY_ROOT}) nicht gefunden — falle auf Build-Host-Libs zurück." >&2
    echo "[WARN]    Das AppImage kann dann auf älteren Ziel-Systemen mit Glibc-Symbolfehlern scheitern." >&2
    GST_PLUGIN_SRC="/usr/lib/x86_64-linux-gnu/gstreamer-1.0"
    GST_LIB_SRC="/usr/lib/x86_64-linux-gnu"
    GST_SCANNER_SRC="/usr/lib/x86_64-linux-gnu/gstreamer1.0/gstreamer-1.0/gst-plugin-scanner"
    FFMPEG_SRC="$(command -v ffmpeg 2>/dev/null || true)"
    FFPROBE_SRC="$(command -v ffprobe 2>/dev/null || true)"
fi

# ── Hilfsfunktionen ───────────────────────────────────────────────────────────
log()  { echo "[build] $*"; }
warn() { echo "[WARN]  $*" >&2; }

fetch() {
    local url="$1" dest="$2"
    if [[ ! -f "$dest" ]]; then
        log "Download: $(basename "$dest")"
        curl -fsSL --retry 3 -o "$dest" "$url"
        chmod +x "$dest"
    fi
}

# Iterative Library-Sammlung: alle .so-Deps einer Liste von Dateien kopieren
# copy_libs <outdir> <file1> [file2 ...]
# SONAME → Pfad auflösen. JAMMY_ROOT (Ziel-ABI) hat Vorrang vor dem Build-Host —
# sonst landen z.B. transitive Deps von jammy-Paketen (libexpat, libpcre1) über
# den Host-ldconfig-Cache in einer falschen (zu neuen) Glibc-Version im Bundle.
# Bewusst KEIN `ldd $file`-Aufruf mit umgebogenem LD_LIBRARY_PATH — würde auch
# ld-linux/libc selbst über jammy auflösen und die aufrufende Shell zerschießen.
_LDCONFIG_CACHE="$(/sbin/ldconfig -p 2>/dev/null)"

_resolve_soname() {
    local soname="$1" d
    if [[ -n "${JAMMY_ROOT:-}" && -d "${JAMMY_ROOT}" ]]; then
        for d in "${JAMMY_ROOT}/usr/lib/x86_64-linux-gnu" "${JAMMY_ROOT}/lib/x86_64-linux-gnu"; do
            [[ -e "${d}/${soname}" ]] && { echo "${d}/${soname}"; return 0; }
        done
    fi
    awk -v s="$soname" '$1==s{print $NF; exit}' <<< "$_LDCONFIG_CACHE"
}

copy_libs() {
    local outdir="$1"; shift
    local seen_file; seen_file="$(mktemp)"
    local queue_file; queue_file="$(mktemp)"

    # Initiale Dateien in Queue schreiben
    for f in "$@"; do [[ -f "$f" ]] && echo "$f" >> "$queue_file"; done

    while [[ -s "$queue_file" ]]; do
        # Erste Zeile lesen und entfernen
        local file; file="$(head -n1 "$queue_file")"
        sed -i '1d' "$queue_file"

        local base; base="$(basename "$file")"

        # Bereits verarbeitet?
        grep -qxF "$base" "$seen_file" 2>/dev/null && continue
        echo "$base" >> "$seen_file"

        # Datei kopieren (falls noch nicht da)
        if [[ ! -f "${outdir}/${base}" ]]; then
            cp -aL "$file" "${outdir}/${base}" 2>/dev/null || true
        fi

        # Symlink-Ziel auch kopieren
        if [[ -L "$file" ]]; then
            local real; real="$(realpath "$file" 2>/dev/null || true)"
            if [[ -n "$real" && -f "$real" ]]; then
                local rbase; rbase="$(basename "$real")"
                if ! grep -qxF "$rbase" "$seen_file" 2>/dev/null; then
                    [[ ! -f "${outdir}/${rbase}" ]] && cp -a "$real" "${outdir}/${rbase}" 2>/dev/null || true
                    echo "$rbase" >> "$seen_file"
                fi
            fi
        fi

        # NEEDED-Einträge (statisch aus dem ELF gelesen) auflösen und in Queue aufnehmen
        while IFS= read -r soname; do
            [[ -z "$soname" ]]             && continue
            [[ "$soname" == *"ld-linux"* ]] && continue
            [[ "$soname" == libc.so*      ]] && continue
            [[ "$soname" == libpthread*   ]] && continue
            [[ "$soname" == libm.so*      ]] && continue
            [[ "$soname" == libdl.so*     ]] && continue
            [[ "$soname" == librt.so*     ]] && continue
            [[ "$soname" == libutil.so*   ]] && continue
            grep -qxF "$soname" "$seen_file" 2>/dev/null && continue
            local resolved; resolved="$(_resolve_soname "$soname")"
            [[ -n "$resolved" ]] && echo "$resolved" >> "$queue_file"
        done < <(readelf -d "$file" 2>/dev/null | grep -oP 'Shared library: \[\K[^\]]+' || true)
    done

    rm -f "$seen_file" "$queue_file"
}

# ── Build-Modus ───────────────────────────────────────────────────────────────
# CLEAN_BUILD=1 (Standard): Media, Bilder, Marina-Ordner, Playlisten ausschließen;
#   von templates/grafik nur 02700111 und dve-lower-third einbinden.
# CLEAN_BUILD=0: Alles einschließen.
# Env-Var überschreibt die Abfrage: CLEAN_BUILD=0 ./build_appimage.sh
if [[ -z "${CLEAN_BUILD:-}" ]]; then
    echo ""
    echo "┌─────────────────────────────────────────────────────────┐"
    echo "│  Build-Modus                                             │"
    echo "├─────────────────────────────────────────────────────────┤"
    echo "│  [J] CLEAN  — kein media/, keine images/, kein marina/, │"
    echo "│              keine playlists/, Grafik-Templates nur:    │"
    echo "│              02700111 + dve-lower-third                  │"
    echo "│  [n] VOLL   — alles einschließen                         │"
    echo "└─────────────────────────────────────────────────────────┘"
    _BUILD_ANS=""
    if [[ -t 0 ]]; then
        read -r -p "  Auswahl [J/n]: " _BUILD_ANS
    else
        echo "  Nicht-interaktiv (kein TTY) — Standard CLEAN wird verwendet (CLEAN_BUILD=0 zum Ändern)"
    fi
    if [[ "${_BUILD_ANS,,}" == "n" ]]; then
        CLEAN_BUILD=0
    else
        CLEAN_BUILD=1
    fi
fi
log "Build-Modus: $([[ ${CLEAN_BUILD} -eq 1 ]] && echo "CLEAN" || echo "VOLL")"

# ── Aufräumen & Vorbereiten ───────────────────────────────────────────────────
log "Aufräumen: ${BUILD_DIR}"
rm -rf "$BUILD_DIR"
mkdir -p "$APPDIR" "$TOOLS_DIR"

# ── Tools herunterladen ───────────────────────────────────────────────────────
APPIMAGETOOL="${TOOLS_DIR}/appimagetool-x86_64.AppImage"
fetch "https://github.com/AppImage/AppImageKit/releases/download/continuous/appimagetool-x86_64.AppImage" \
      "$APPIMAGETOOL"

# ── AppDir-Struktur ───────────────────────────────────────────────────────────
APP_USR="${APPDIR}/usr"
APP_BIN="${APP_USR}/bin"
APP_LIB="${APP_USR}/lib"
APP_GST="${APP_USR}/lib/gstreamer-1.0"
APP_GSTTOOLS="${APP_USR}/lib/gstreamer1.0/gstreamer-1.0"
APP_SRC="${APPDIR}/app"

mkdir -p "$APP_BIN" "$APP_LIB" "$APP_GST" "$APP_GSTTOOLS" "$APP_SRC"

BASE_APPS_DEB="gstreamer1.0-plugins-base-apps_1.20.1-1ubuntu0.11_amd64.deb"
BASE_APPS_URL="http://archive.ubuntu.com/ubuntu/pool/main/g/gst-plugins-base1.0/${BASE_APPS_DEB}"
BASE_APPS_SHA256="16ffba5ef02d12cb4e60ae433a92ba5368fb789c9ec57e2b6e2f257cc096283d"

# ── 0. ABI-kritische Basis-Libs zuerst aus JAMMY_ROOT vorlegen ────────────────
# copy_libs() überspringt Dateien, die bereits im Zielverzeichnis liegen — daher
# müssen die Ziel-ABI-Versionen von libstdc++/libgcc/libatomic VOR dem
# Node-Bundling (das sonst die Build-Host-Versionen mitzieht) kopiert werden.
if [[ -d "$JAMMY_ROOT" ]]; then
    log "Basis-Libs (libstdc++/libgcc/libatomic) aus ${JAMMY_ROOT}..."
    for pat in 'libstdc++.so*' 'libgcc_s.so*' 'libatomic.so*'; do
        for f in "${GST_LIB_SRC}/"${pat}; do
            [[ -f "$f" || -L "$f" ]] && cp -aL "$f" "${APP_LIB}/$(basename "$f")" 2>/dev/null || true
        done
    done
fi

# ── 1. Node.js ────────────────────────────────────────────────────────────────
log "Node.js: ${NODE_BIN}"
cp -a "$NODE_BIN" "${APP_BIN}/node"
for bin in npm npx; do
    [[ -f "${NODE_DIR}/${bin}" ]] && cp -a "${NODE_DIR}/${bin}" "${APP_BIN}/${bin}" || true
done
copy_libs "$APP_LIB" "$NODE_BIN"

# ── 2. Anwendungsquellen ──────────────────────────────────────────────────────
log "App-Quellen: ${SCRIPT_DIR}"
(
    cd "${SCRIPT_DIR}"
    _CLEAN_EXCLUDES=()
    if [[ "${CLEAN_BUILD:-1}" == "1" ]]; then
        _CLEAN_EXCLUDES=(
            '--exclude=./media'
            '--exclude=./images'
            '--exclude=./marina'
            '--exclude=./playlists'
            '--exclude=./templates/grafik'
        )
    fi
    tar --create \
        --exclude='./node_modules' \
        --exclude='./build_appimage_tmp' \
        --exclude='./.git' \
        --exclude='./releases' \
        --exclude='./*.AppImage' \
        --exclude='./asrun' \
        --exclude='./recordings' \
        --exclude='./library.json' \
        --exclude='./startlog.log' \
        --exclude='./gst_audio.log' \
        --exclude='./*.zip' \
        --exclude='./*.deb' \
        --exclude='./*.pem' \
        --exclude='./users.json' \
        --exclude='./settings.json.*' \
        --exclude='./channels.json' \
        --exclude='./channels' \
        --exclude='./.claude' \
        --exclude='./.supervisor-state.json' \
        --exclude='./.decklink-restarts.json' \
        --exclude='./third_party/gst-base-apps' \
        "${_CLEAN_EXCLUDES[@]}" \
        . \
    | tar --extract --directory="${APP_SRC}"
)
mkdir -p "${APP_SRC}/asrun"

# Clean-Modus: nur die zwei erlaubten Grafik-Templates einbinden
if [[ "${CLEAN_BUILD:-1}" == "1" ]]; then
    mkdir -p "${APP_SRC}/templates/grafik"
    for _tmpl in "02700111" "dve-lower-third"; do
        _tmpl_src="${SCRIPT_DIR}/templates/grafik/${_tmpl}"
        if [[ -d "${_tmpl_src}" ]]; then
            cp -r "${_tmpl_src}" "${APP_SRC}/templates/grafik/${_tmpl}"
            log "Grafik-Template eingebunden: ${_tmpl}"
        else
            warn "Grafik-Template nicht gefunden: ${_tmpl}"
        fi
    done
fi

# ── 3. node_modules ──────────────────────────────────────────────────────────
log "node_modules: ${NODE_MODULES_SRC}"
cp -a "${NODE_MODULES_SRC}" "${APPDIR}/node_modules"

# Deps aller nativen Addons
log "Native Addon Dependencies..."
mapfile -t ADDONS < <(find "${APPDIR}/node_modules" -name '*.node' 2>/dev/null || true)
[[ ${#ADDONS[@]} -gt 0 ]] && copy_libs "$APP_LIB" "${ADDONS[@]}"

# ── 4. GStreamer-Plugins ──────────────────────────────────────────────────────
log "GStreamer-Plugins: ${GST_PLUGIN_SRC}"
if [[ -d "$GST_PLUGIN_SRC" ]]; then
    cp -a "${GST_PLUGIN_SRC}/." "${APP_GST}/"
    log "GStreamer Plugin-Dependencies..."
    mapfile -t GST_PLUGINS < <(find "${APP_GST}" -name '*.so' 2>/dev/null || true)
    [[ ${#GST_PLUGINS[@]} -gt 0 ]] && copy_libs "$APP_LIB" "${GST_PLUGINS[@]}"
else
    warn "GStreamer-Plugin-Verzeichnis nicht gefunden: ${GST_PLUGIN_SRC}"
fi

# ── 4b. MTL (Intel Media Transport Library / ST2110 auf E810, optional) ──────
# Setzt voraus, dass scripts/install-mtl.sh vorher EINMALIG auf der Build-
# Maschine gelaufen ist (baut third_party/mtl/build + .../gst-install). Fehlt
# das Verzeichnis, wird MTL einfach übersprungen — das AppImage bleibt ohne
# ST2110-Unterstützung lauffähig (kein Hard-Fail, analog zum fehlenden
# GST_PLUGIN_SRC-Fall oben).
MTL_SRC_DIR="${MTL_SRC_DIR:-${SCRIPT_DIR}/third_party/mtl}"
if [[ -d "${MTL_SRC_DIR}/build/lib" && -d "${MTL_SRC_DIR}/gst-install" ]]; then
    log "MTL (Intel E810/ST2110): ${MTL_SRC_DIR}"
    mapfile -t MTL_LIBS < <(find "${MTL_SRC_DIR}/build/lib" -name '*.so*' 2>/dev/null || true)
    [[ ${#MTL_LIBS[@]} -gt 0 ]] && copy_libs "$APP_LIB" "${MTL_LIBS[@]}"
    mapfile -t MTL_PLUGINS < <(find "${MTL_SRC_DIR}/gst-install" -name '*.so' 2>/dev/null || true)
    if [[ ${#MTL_PLUGINS[@]} -gt 0 ]]; then
        # Direkt in APP_GST (wie die übrigen GStreamer-Plugins) — greift automatisch
        # über den bestehenden GST_PLUGIN_PATH-Export in AppRun, keine eigene env-Datei nötig.
        cp -a "${MTL_PLUGINS[@]}" "${APP_GST}/"
        copy_libs "$APP_LIB" "${MTL_PLUGINS[@]}"
    fi
    # nicctl.sh (+ Begleit-Skripte) für den AF_XDP-Auto-Bind in AppRun mitliefern
    if [[ -d "${MTL_SRC_DIR}/script" ]]; then
        mkdir -p "${APP_USR}/lib/mtl-script"
        cp -a "${MTL_SRC_DIR}/script/." "${APP_USR}/lib/mtl-script/"
    fi
else
    warn "MTL nicht gefunden (${MTL_SRC_DIR}) — AppImage wird ohne ST2110/E810-Unterstützung gebaut (scripts/install-mtl.sh vorher laufen lassen, falls gewünscht)."
fi

# ── 4c. avvideofilter (libavfilter-Element, Framerate-Konvertierung "blend") ──
# Optionales Plugin von https://github.com/emcodem/avvideofilter (LGPL-2.1+,
# self-contained mit eigenem FFmpeg, Namen *_avvf → keine Kollision mit gst-libav).
# Release wird per sha256 geprüft und unter third_party/avvideofilter gecacht.
# Fehlt es (offline etc.), wird ohne gebaut — frameRateConversion=blend fällt
# dann zur Laufzeit auf videorate zurück.
AVVF_VERSION="${AVVF_VERSION:-0.1.2}"
AVVF_SHA256="${AVVF_SHA256:-5a0a128d1033d9e8f76756c1840a7be08e1da94db04b14230bfcd9fed6d2d5ea}"
AVVF_TGZ_NAME="avvideofilter-linux-amd64-glibc2.35-gst1.20.tar.gz"
AVVF_DIR="${SCRIPT_DIR}/third_party/avvideofilter/${AVVF_VERSION}"
AVVF_TGZ="${AVVF_DIR}/${AVVF_TGZ_NAME}"
if [[ ! -f "$AVVF_TGZ" ]]; then
    mkdir -p "$AVVF_DIR"
    curl -fsSL -o "$AVVF_TGZ" \
        "https://github.com/emcodem/avvideofilter/releases/download/v${AVVF_VERSION}/${AVVF_TGZ_NAME}" 2>/dev/null \
        || { rm -f "$AVVF_TGZ"; warn "avvideofilter-Download fehlgeschlagen — AppImage ohne blend-Framerate-Konvertierung."; }
fi
if [[ -f "$AVVF_TGZ" ]]; then
    if [[ "$(sha256sum "$AVVF_TGZ" | cut -d' ' -f1)" != "$AVVF_SHA256" ]]; then
        warn "avvideofilter: sha256 stimmt nicht — übersprungen (Datei gelöscht)."
        rm -f "$AVVF_TGZ"
    else
        log "avvideofilter ${AVVF_VERSION}"
        AVVF_TMP="$(mktemp -d)"
        tar -xzf "$AVVF_TGZ" -C "$AVVF_TMP" --strip-components=1
        cp -a "${AVVF_TMP}/libgstavvideofilter.so" "${APP_GST}/"
        # FFmpeg-Libs nach APP_LIB (LD_LIBRARY_PATH + RPATH $ORIGIN/../lib), nicht in
        # APP_GST: der Plugin-Scanner würde sie sonst als (ungültige) Plugins probieren.
        cp -a "${AVVF_TMP}/avvideofilter-ffmpeg/"*_avvf.so* "${APP_LIB}/"
        mkdir -p "${APP_USR}/share/licenses/avvideofilter"
        cp -a "${AVVF_TMP}/COPYING" "${AVVF_TMP}/avvideofilter-ffmpeg/"{LICENSE.md,COPYING.LGPLv2.1,BUILDINFO.txt} \
            "${APP_USR}/share/licenses/avvideofilter/" 2>/dev/null || true
        rm -rf "$AVVF_TMP"
    fi
fi

# ── 5. GStreamer-Kernbibliotheken ─────────────────────────────────────────────
log "GStreamer-Kernbibliotheken..."
GST_CORE_PATTERNS=(
    libgstreamer-1.0.so* libgstbase-1.0.so* libgstaudio-1.0.so*
    libgstvideo-1.0.so* libgstpbutils-1.0.so* libgstapp-1.0.so*
    libgstnet-1.0.so* libgsttag-1.0.so* libgstcontroller-1.0.so*
    libgstgl-1.0.so* libgstrtp-1.0.so* libgstrtsp-1.0.so*
    libgstsdp-1.0.so* libgstallocators-1.0.so* libgstcodecparsers-1.0.so*
    libgstmpegts-1.0.so* libgstplay-1.0.so* libgstplayer-1.0.so*
    libgstwebrtc-1.0.so* libgstbadaudio-1.0.so*
    libglib-2.0.so* libgmodule-2.0.so* libgobject-2.0.so*
    libgio-2.0.so* libffi.so* libz.so* liborc-0.4.so*
    libpulse.so* libpulse-simple.so* libasound.so*
    libavcodec.so* libavformat.so* libavutil.so*
    libswresample.so* libswscale.so* libx264.so* libxml2.so*
)
CORE_FILES=()
for pat in "${GST_CORE_PATTERNS[@]}"; do
    for f in "${GST_LIB_SRC}/"${pat}; do
        [[ -f "$f" || -L "$f" ]] && CORE_FILES+=("$f")
    done
done
[[ ${#CORE_FILES[@]} -gt 0 ]] && copy_libs "$APP_LIB" "${CORE_FILES[@]}"

# libpulsecommon: von libpulse.so per dlopen(bare filename) nachgeladen, daher
# KEIN NEEDED-Eintrag im ELF — copy_libs() (die nur `readelf -d` NEEDED folgt)
# findet es nicht. Ohne diese Datei bricht das gst-plugin-scanning von
# libgstpulseaudio.so lautlos ab ("no element pulsesink"), sobald das Zielsystem
# nicht zufällig dieselbe Version unter dem hart einkompilierten RUNPATH
# (/usr/lib/x86_64-linux-gnu/pulseaudio/) bereitstellt. LD_LIBRARY_PATH (in
# AppRun gesetzt) hat Vorrang vor diesem RUNPATH, daher reicht es, die Datei
# flach in APP_LIB abzulegen.
for f in "${GST_LIB_SRC}/pulseaudio/"libpulsecommon-*.so; do
    [[ -f "$f" ]] && cp -aL "$f" "${APP_LIB}/$(basename "$f")" && log "libpulsecommon: $(basename "$f")"
done

# ── 5b. ffmpeg / ffprobe ──────────────────────────────────────────────────────
for _bin in ffmpeg ffprobe; do
    _bin_var="${_bin^^}_SRC"
    _bin_path="${!_bin_var:-}"
    if [[ -n "$_bin_path" && -f "$_bin_path" ]]; then
        log "Bundling ${_bin}: ${_bin_path}"
        cp -aL "$_bin_path" "${APP_BIN}/${_bin}"
        copy_libs "$APP_LIB" "$_bin_path"
    else
        warn "${_bin} nicht gefunden — wird vom Zielsystem benötigt"
    fi
done

# ── 5c. GStreamer-Werkzeuge (Kartenerkennung + DeckLink-Öffnungstest) ─────────
# gst-device-monitor liegt in gstreamer1.0-plugins-base-apps; fehlt es im
# Jammy-Baum, wird das Paket (sha256-gepinnt) gecacht und entpackt.
GST_TOOLS_SRC="${JAMMY_ROOT}/usr/bin"
[[ -d "$JAMMY_ROOT" ]] || GST_TOOLS_SRC="/usr/bin"
for _bin in gst-launch-1.0 gst-inspect-1.0 gst-device-monitor-1.0; do
    _src="${GST_TOOLS_SRC}/${_bin}"
    if [[ ! -f "$_src" && "$_bin" == "gst-device-monitor-1.0" ]]; then
        _deb="${SCRIPT_DIR}/third_party/gst-base-apps/${BASE_APPS_DEB}"
        if [[ ! -f "$_deb" ]]; then
            mkdir -p "$(dirname "$_deb")"
            curl -fsSL -o "$_deb" "${BASE_APPS_URL}" || rm -f "$_deb"
        fi
        if [[ -f "$_deb" ]] && [[ "$(sha256sum "$_deb" | cut -d' ' -f1)" == "$BASE_APPS_SHA256" ]]; then
            _tmpd="$(mktemp -d)"
            dpkg -x "$_deb" "$_tmpd"
            cp -a "${_tmpd}/usr/bin/${_bin}" "${APP_BIN}/${_bin}"
            copy_libs "$APP_LIB" "${APP_BIN}/${_bin}"
            rm -rf "$_tmpd"
            continue
        fi
        warn "${_deb}: fehlt oder sha256 falsch"
    fi
    [[ -f "$_src" ]] || { echo "[build] FEHLER: ${_bin} nicht gefunden — ohne dieses Tool keine Kartenerkennung" >&2; exit 1; }
    cp -aL "$_src" "${APP_BIN}/${_bin}"
    copy_libs "$APP_LIB" "$_src"
done

# ── 6. gst-plugin-scanner ─────────────────────────────────────────────────────
if [[ -f "$GST_SCANNER_SRC" ]]; then
    log "gst-plugin-scanner"
    cp -a "$GST_SCANNER_SRC" "${APP_GSTTOOLS}/gst-plugin-scanner"
    copy_libs "$APP_LIB" "$GST_SCANNER_SRC"
fi

# ── 6b. Chrome Headless Shell (Puppeteer / oGraf) ─────────────────────────────
log "Chrome Headless Shell suchen..."
CHROME_BIN=""
CHROME_SEARCH_DIRS=(
    "${XDG_CACHE_HOME:-${HOME}/.cache}/puppeteer/chrome-headless-shell"
    "/home/infantilo/.cache/puppeteer/chrome-headless-shell"
)
for _dir in "${CHROME_SEARCH_DIRS[@]}"; do
    if [[ -d "$_dir" ]]; then
        _found="$(find "$_dir" -name "chrome-headless-shell" -type f 2>/dev/null | head -1)"
        [[ -n "$_found" ]] && { CHROME_BIN="$_found"; break; }
    fi
done

if [[ -n "$CHROME_BIN" ]]; then
    CHROME_SRC_DIR="$(dirname "$CHROME_BIN")"
    APP_CHROME="${APP_USR}/lib/chrome-headless-shell"
    log "Chrome Headless Shell: ${CHROME_SRC_DIR}"
    mkdir -p "$APP_CHROME"
    cp -a "${CHROME_SRC_DIR}/." "${APP_CHROME}/"
    chmod +x "${APP_CHROME}/chrome-headless-shell" 2>/dev/null || true
    log "Chrome Headless Shell eingebunden ($(du -sh "$APP_CHROME" | cut -f1))"
else
    warn "Chrome Headless Shell nicht gefunden — oGraf/Puppeteer ohne eigenes Chrome"
    warn "  Installieren: npx puppeteer browsers install chrome-headless-shell"
fi

# ── 7. patchelf ───────────────────────────────────────────────────────────────
if command -v patchelf &>/dev/null; then
    log "patchelf: RPATH setzen..."
    find "${APPDIR}" \( -name '*.node' -o -name 'node' \) | while read -r bin; do
        patchelf --set-rpath '$ORIGIN/../usr/lib:$ORIGIN/../../usr/lib' "$bin" 2>/dev/null || true
    done
    find "${APP_GST}" -name '*.so' | while read -r so; do
        patchelf --set-rpath '$ORIGIN/../lib' "$so" 2>/dev/null || true
    done
else
    warn "patchelf nicht gefunden – empfohlen: sudo apt install patchelf"
fi

# ── 8. settings.json ──────────────────────────────────────────────────────────
if [[ ! -f "${APP_SRC}/settings.json" ]]; then
    cat > "${APP_SRC}/settings.json" <<'JSON'
{
  "idleSource": "smpte",
  "idleImagePath": "IndianHeadTestPattern16x9.png",
  "width": 640,
  "height": 360,
  "fps": 25,
  "debugEnabled": false,
  "debugVerbose": false,
  "autoGap": true,
  "gapSource": "idle",
  "audioSink": "fakesink",
  "videoSink": "ximagesink",
  "asRunDir": "",
  "asRunEnabled": true,
  "authEnabled": false,
  "gstDebugFilter": "*:1"
}
JSON
fi

# Entwicklungsmaschinen-Pfade aus dem gebündelten Template entfernen.
# server.js fällt bei fehlenden Feldern auf _writablePath() / WORK_DIR zurück.
node -e "
const fs = require('fs');
const p = '${APP_SRC}/settings.json';
const s = JSON.parse(fs.readFileSync(p, 'utf8'));
['asRunDir','mediaDir','playlistsDir','grafixDir','httpsKey','httpsCert',
 'liveSources','extraOutputs','testRtsp','recordDir','backupMediaDirs'].forEach(k => delete s[k]);
fs.writeFileSync(p, JSON.stringify(s, null, 2));
" 2>/dev/null || { warn "Node konnte settings.json nicht bereinigen — manuelle Prüfung empfohlen"; }

# ── 9. Icon ───────────────────────────────────────────────────────────────────
ICON_SRC=""
for c in "${SCRIPT_DIR}/icon.png" "${SCRIPT_DIR}/public/icon.png" \
          "${SCRIPT_DIR}/assets/icon.png" "${SCRIPT_DIR}/ui/icon.png"; do
    [[ -f "$c" ]] && { ICON_SRC="$c"; break; }
done
if [[ -n "$ICON_SRC" ]]; then
    cp "$ICON_SRC" "${APPDIR}/PipelineController.png"
else
    # 1×1 PNG Platzhalter
    base64 -d <<'EOF' > "${APPDIR}/PipelineController.png"
iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==
EOF
fi
mkdir -p "${APP_USR}/share/icons/hicolor/256x256/apps"
cp "${APPDIR}/PipelineController.png" \
   "${APP_USR}/share/icons/hicolor/256x256/apps/PipelineController.png"

# ── 10. .desktop ──────────────────────────────────────────────────────────────
cat > "${APPDIR}/PipelineController.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Pipeline Controller
Comment=GStreamer Broadcast Playout Controller
Exec=PipelineController
Icon=PipelineController
Categories=AudioVideo;Video;
Terminal=false
EOF
mkdir -p "${APP_USR}/share/applications"
cp "${APPDIR}/PipelineController.desktop" \
   "${APP_USR}/share/applications/PipelineController.desktop"

# ── 11. AppRun ────────────────────────────────────────────────────────────────
cat > "${APPDIR}/AppRun" <<'APPRUN'
#!/usr/bin/env bash
set -euo pipefail

APPDIR="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
export APPDIR

export PATH="${APPDIR}/usr/bin:${PATH}"
export LD_LIBRARY_PATH="${APPDIR}/usr/lib:${LD_LIBRARY_PATH:-}"
export GST_PLUGIN_PATH="${APPDIR}/usr/lib/gstreamer-1.0"
export GST_PLUGIN_SCANNER="${APPDIR}/usr/lib/gstreamer1.0/gstreamer-1.0/gst-plugin-scanner"
export GST_REGISTRY="${XDG_CACHE_HOME:-${HOME}/.cache}/pipeline-controller/registry.x86_64.bin"
mkdir -p "$(dirname "$GST_REGISTRY")"

WORK_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/pipeline-controller"
mkdir -p "${WORK_DIR}/asrun"

# Konfig-Dateien beim ersten Start in WORK_DIR kopieren
if [[ ! -f "${WORK_DIR}/settings.json" ]]; then
    cp "${APPDIR}/app/settings.json" "${WORK_DIR}/settings.json"
fi
for _cfg in audio_config.json grafik_hotkeys.json users.json; do
    if [[ ! -f "${WORK_DIR}/${_cfg}" && -f "${APPDIR}/app/${_cfg}" ]]; then
        cp "${APPDIR}/app/${_cfg}" "${WORK_DIR}/${_cfg}"
    fi
done

# oGraf-Templates: beim ersten Start und nach AppImage-Update synchronisieren.
# Nur neue/fehlende Templates werden kopiert — bestehende Nutzer-Templates bleiben erhalten.
_TMPL_SRC="${APPDIR}/app/templates/grafik"
_TMPL_DST="${WORK_DIR}/templates/grafik"
mkdir -p "${_TMPL_DST}"
if [[ -d "${_TMPL_SRC}" ]]; then
    if command -v rsync &>/dev/null; then
        rsync -a --ignore-existing "${_TMPL_SRC}/" "${_TMPL_DST}/"
    else
        cp -rn "${_TMPL_SRC}/." "${_TMPL_DST}/" 2>/dev/null || true
    fi
fi

# Playlists: beim ersten Start in WORK_DIR kopieren (schreibbar).
# Bestehende User-Playlists werden nicht überschrieben.
_PL_SRC="${APPDIR}/app/playlists"
_PL_DST="${WORK_DIR}/playlists"
mkdir -p "${_PL_DST}"
if [[ -d "${_PL_SRC}" ]]; then
    cp -rn "${_PL_SRC}/." "${_PL_DST}/" 2>/dev/null || true
fi

# Media: Env-Var-Fallback auf squashfs-Kopie, solange settings.json kein mediaDir setzt.
# Der User kann dies durch Setzen von "mediaDir" in settings.json überschreiben.
if [[ -z "${MEDIA_DIR:-}" && -d "${APPDIR}/app/media" ]]; then
    export MEDIA_DIR="${APPDIR}/app/media"
fi

# ── Puppeteer / oGraf: Chrome Headless Shell ──────────────────────────────────
# Chrome muss auf einem beschreibbaren Dateisystem laufen (nicht direkt aus
# squashfs). Beim ersten Start (oder nach AppImage-Update) wird es extrahiert.
_CHROME_IN_APPDIR="${APPDIR}/usr/lib/chrome-headless-shell/chrome-headless-shell"
_CHROME_USER_DIR="${WORK_DIR}/chrome-headless-shell"
_CHROME_USER_BIN="${_CHROME_USER_DIR}/chrome-headless-shell"

if [[ -f "$_CHROME_IN_APPDIR" ]]; then
    _NEED_EXTRACT=0
    if [[ ! -x "$_CHROME_USER_BIN" ]]; then
        _NEED_EXTRACT=1
    elif [[ -n "${APPIMAGE:-}" && "$APPIMAGE" -nt "$_CHROME_USER_BIN" ]]; then
        _NEED_EXTRACT=1
    fi
    if [[ "$_NEED_EXTRACT" -eq 1 ]]; then
        echo "[AppRun] Extrahiere Chrome Headless Shell → ${_CHROME_USER_DIR} ..."
        rm -rf "$_CHROME_USER_DIR"
        mkdir -p "$_CHROME_USER_DIR"
        cp -a "${APPDIR}/usr/lib/chrome-headless-shell/." "${_CHROME_USER_DIR}/"
        chmod +x "$_CHROME_USER_BIN"
        echo "[AppRun] Chrome Headless Shell bereit."
    fi
    export PUPPETEER_EXECUTABLE_PATH="$_CHROME_USER_BIN"
fi
export PUPPETEER_CACHE_DIR="${WORK_DIR}/puppeteer-cache"
export PUPPETEER_SKIP_DOWNLOAD=1

cd "${APPDIR}/app"

# ── Absturz-resistenter Start: persistentes Logfile + Auto-Restart-Loop ──────
# Hintergrund: Auf abgeschotteten Zielrechnern (kein Internet, nur Jumphost+RDP)
# ist es extrem mühsam, Logs/Stacktraces nachträglich einzusammeln. Ein nativer
# Absturz (Segfault im gst-kit-Addon, z.B. bei DeckLink-Quellen) killt den ganzen
# Node-Prozess OHNE dass JS-Handler (uncaughtException) greifen — daher wird hier
# auf Shell-Ebene mitgeschnitten: stdout/stderr laufen dauerhaft in ein Logfile,
# und nach jedem abnormalen Exit sammelt collect-crash-diagnostics.sh automatisch
# Coredump/dmesg/DeckLink-Status in EINEM Report, bevor der Server neu startet.
LOG_DIR="${WORK_DIR}/logs"
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/server.log"
# Logfile beim Start auf die letzten 5000 Zeilen begrenzen (kein unbegrenztes Wachstum)
if [[ -f "$LOG_FILE" ]]; then
    tail -n 5000 "$LOG_FILE" > "${LOG_FILE}.tmp" 2>/dev/null && mv "${LOG_FILE}.tmp" "$LOG_FILE"
fi

ulimit -c unlimited 2>/dev/null || true

# ── Hardware-Erkennung (DeckLink / NVIDIA) ────────────────────────────────────
# Läuft VOR dem Node-Start, damit (a) sofort im Log sichtbar ist, ob die Karten
# überhaupt erkannt wurden (statt erst nach evtl. langwierigem Geräte-Scan in
# Node), und (b) Node per Env-Var weiß, ob es DeckLink/NVIDIA-Pfade überhaupt
# probieren muss — vermeidet unnötige gst-device-monitor-Scans und Log-Rauschen
# auf Maschinen ohne diese Hardware.
HW_DECKLINK_PRESENT=0
if lsmod 2>/dev/null | grep -i blackmagic >/dev/null; then
    HW_DECKLINK_PRESENT=1
elif command -v lspci &>/dev/null && lspci 2>/dev/null | grep -i blackmagic >/dev/null; then
    HW_DECKLINK_PRESENT=1
fi
export HW_DECKLINK_PRESENT

HW_NVIDIA_PRESENT=0
if command -v nvidia-smi &>/dev/null && nvidia-smi -L &>/dev/null; then
    HW_NVIDIA_PRESENT=1
elif command -v lspci &>/dev/null && lspci 2>/dev/null | grep -i nvidia >/dev/null; then
    HW_NVIDIA_PRESENT=1
fi
export HW_NVIDIA_PRESENT

# E810-Erkennung + AF_XDP-Auto-Bind (Intel MTL/ST2110): läuft bei JEDEM Start,
# idempotent (nicctl.sh af_xdp ist ein Bind-Aufruf, kein Toggle) und best-effort —
# ein Fehler hier (fehlende Berechtigung, kein Treffer, nicctl.sh nicht gebündelt)
# darf den restlichen Programmstart nie blockieren, exakt wie oben bei DeckLink/
# NVIDIA. Voraussetzung für den Bind-Schritt: passwortloses sudo für nicctl.sh auf
# der Zielmaschine (einmaliger Ops-Setup-Schritt, sonst bleibt ST2110 inaktiv und
# die App läuft normal ohne E810-Unterstützung weiter).
HW_E810_PRESENT=0
_E810_PCI_ADDRS=()
if command -v lspci &>/dev/null; then
    while IFS= read -r _addr; do
        [[ -n "$_addr" ]] && _E810_PCI_ADDRS+=("$_addr")
    done < <(lspci -D 2>/dev/null | grep -i "E810" | awk '{print $1}')
fi
[[ ${#_E810_PCI_ADDRS[@]} -gt 0 ]] && HW_E810_PRESENT=1
export HW_E810_PRESENT

HW_E810_BOUND=0
_MTL_NICCTL="${APPDIR}/usr/lib/mtl-script/nicctl.sh"
if [[ $HW_E810_PRESENT -eq 1 && -x "$_MTL_NICCTL" ]]; then
    for _addr in "${_E810_PCI_ADDRS[@]}"; do
        _iface=""
        for _netdir in /sys/bus/pci/devices/"${_addr}"/net/*; do
            [[ -d "$_netdir" ]] && _iface="$(basename "$_netdir")"
        done
        if [[ -n "$_iface" ]]; then
            if sudo -n "$_MTL_NICCTL" af_xdp "$_iface" >>"$LOG_FILE" 2>&1; then
                HW_E810_BOUND=1
                echo "[AppRun] E810 AF_XDP gebunden: ${_iface} (${_addr})" >> "$LOG_FILE"
            else
                echo "[AppRun] E810 AF_XDP-Bind fehlgeschlagen für ${_iface} (${_addr}) — ST2110 bleibt inaktiv" >> "$LOG_FILE"
            fi
        fi
    done
elif [[ $HW_E810_PRESENT -eq 1 ]]; then
    echo "[AppRun] E810 erkannt, aber nicctl.sh nicht gebündelt (MTL nicht im Build enthalten)" >> "$LOG_FILE"
fi
export HW_E810_BOUND

_E810_LOG_STATUS="nicht gefunden"
_E810_SHORT_STATUS="✗ nicht gefunden"
if [[ $HW_E810_PRESENT -eq 1 ]]; then
    if [[ $HW_E810_BOUND -eq 1 ]]; then
        _E810_LOG_STATUS="gefunden (AF_XDP gebunden)"
        _E810_SHORT_STATUS="✓ gefunden (AF_XDP ✓)"
    else
        _E810_LOG_STATUS="gefunden (AF_XDP nicht gebunden)"
        _E810_SHORT_STATUS="✓ gefunden (AF_XDP ✗)"
    fi
fi

{
    echo "=== AppRun: Hardware-Erkennung $(date -Is) ==="
    echo "  DeckLink: $([[ $HW_DECKLINK_PRESENT -eq 1 ]] && echo "gefunden" || echo "nicht gefunden")"
    echo "  NVIDIA:   $([[ $HW_NVIDIA_PRESENT -eq 1 ]] && echo "gefunden" || echo "nicht gefunden")"
    echo "  E810:     ${_E810_LOG_STATUS}"
} >> "$LOG_FILE"
echo "[AppRun] DeckLink: $([[ $HW_DECKLINK_PRESENT -eq 1 ]] && echo "✓ gefunden" || echo "✗ nicht gefunden") | NVIDIA: $([[ $HW_NVIDIA_PRESENT -eq 1 ]] && echo "✓ gefunden" || echo "✗ nicht gefunden") | E810: ${_E810_SHORT_STATUS}"

# ── Port aus settings.json lesen (Fallback: 3000) ────────────────────────────
_PORT="${PORT:-3000}"
if [[ -f "${WORK_DIR}/settings.json" ]]; then
    _PORT_READ="$(python3 -c "import json,sys; d=json.load(open('${WORK_DIR}/settings.json')); print(d.get('port', 3000))" 2>/dev/null || true)"
    [[ -n "$_PORT_READ" ]] && _PORT="$_PORT_READ"
fi

echo "[AppRun] Server startet auf http://localhost:${_PORT}"
echo "[AppRun] Log: ${LOG_FILE}"
echo "[AppRun] Konfiguration: ${WORK_DIR}/settings.json"

# Browser nach 3s automatisch öffnen (nur beim ersten Start, nicht nach Neustart)
_BROWSER_OPENED=0

# ── Crash-Resilienz ──────────────────────────────────────────────────────────
# - Core-Dumps erlauben (falls die Distribution es zulässt).
# - Node läuft (sofern gdb installiert ist) standardmäßig unter gdb (Batch-Modus), damit
#   der native Backtrace OHNE Coredump/apport/coredumpctl im Diagnose-Report landet.
#   PC_GDB=0 schaltet gdb ab.
# - Crash-Schleife (Absturz < 60s nach Start): Backoff + Safe-Mode-Stufen, die der
#   Server über PC_SAFE_MODE auswertet (1 = Software-Decode/-Compositor,
#   2 = Pipeline nicht automatisch starten → UI bleibt erreichbar und zeigt den Report).
# - Exit-Code 75 = vom Server gewünschter Neustart (z.B. "Safe-Mode verlassen").
ulimit -c unlimited 2>/dev/null || true
mkdir -p "${WORK_DIR}/diagnostics" 2>/dev/null || true
_CRASH_COUNT=0
_SAFE_MODE=0
export PC_SAFE_MODE=0
export PC_SUPERVISED=1   # AppRun startet bei Exit-Code 75 (z.B. DeckLink-Handle-Recovery) neu

# Verwaiste Instanzen dieses Kanals beenden: eine zweite oder per Ctrl+Z angehaltene Instanz
# (Status T) hält die DeckLink-Karte belegt → "state change failed" beim Master-Start.
# Betroffen sind NUR Prozesse desselben Benutzers mit demselben Datenverzeichnis
# (PC_DATA_DIR bzw. Standard) — andere Kanäle des Multi-Channel-Betriebs bleiben unberührt.
# Abschalten: PC_KILL_STALE=0.
_pc_env_of() { tr '\0' '\n' < "/proc/$1/environ" 2>/dev/null | sed -n "s/^$2=//p" | head -n1; }
_kill_stale_instances() {
    local my_data="${PC_DATA_DIR:-}" pid ppid pcomm victims=() own
    own=" $$ $BASHPID "
    for pid in $(pgrep -u "$(id -u)" -f 'appimage_bootstrap\.js' 2>/dev/null); do
        [[ "$own" == *" $pid "* ]] && continue
        [[ "$(ps -o comm= -p "$pid" 2>/dev/null)" == node* ]] || continue   # nur Node-Prozesse, nie Shells/gdb
        [[ "$(_pc_env_of "$pid" PC_DATA_DIR)" == "$my_data" ]] || continue
        victims+=("$pid")
    done
    (( ${#victims[@]} )) || return 0
    echo "[AppRun] ⚠ Beende verwaiste Instanz(en): ${victims[*]} (hielten ggf. die DeckLink-Karte belegt)"
    echo "[AppRun] ⚠ verwaiste Instanzen beendet: ${victims[*]}" >> "$LOG_FILE" 2>/dev/null || true
    for pid in "${victims[@]}"; do
        ppid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"
        pcomm="$(ps -o comm= -p "${ppid:-0}" 2>/dev/null)"
        kill -CONT "$pid" 2>/dev/null; kill -TERM "$pid" 2>/dev/null
        [[ "$pcomm" == "gdb" ]] && { kill -CONT "$ppid" 2>/dev/null; kill -TERM "$ppid" 2>/dev/null; }
    done
    sleep 3
    for pid in "${victims[@]}"; do
        kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
    done
    sleep 1
    export PC_KILLED_STALE="${victims[*]}"
}
if [[ "${PC_KILL_STALE:-1}" != "0" ]]; then _kill_stale_instances || true; fi

# Startet Node unter gdb; stdout/stderr des Servers gehen weiter ins Server-Log.
# Gibt den ermittelten Node-Exit-Code zurück (139 bei Signal) und schreibt den
# gdb-Backtrace nach $1.
_run_node_gdb() {
    local bt_file="$1"; shift
    local cmds; cmds="$(mktemp)"
    {
        echo "set pagination off"
        echo "set confirm off"
        echo "set debuginfod enabled off"
        echo "set startup-with-shell on"
        # Node bekommt die AppImage-Bibliotheken, gdb selbst nicht (siehe unten)
        [[ -n "${LD_LIBRARY_PATH:-}" ]] && echo "set environment LD_LIBRARY_PATH ${LD_LIBRARY_PATH}"
        for _s in SIGPIPE SIGUSR1 SIGUSR2 SIGCHLD SIGALRM SIGHUP SIGWINCH SIGURG SIGPROF SIGINT SIGTERM SIGTSTP SIGCONT; do
            echo "handle $_s nostop noprint pass"
        done
        printf 'set args --require %q %q' "${APPDIR}/app/appimage_bootstrap.js" "${APPDIR}/app/server.js"
        for _a in "$@"; do printf ' %q' "$_a"; done
        printf ' >> %q 2>&1\n' "$LOG_FILE"
        echo "run"
        echo "echo \n===== CRASH-THREAD =====\n"
        echo "bt full 40"
        echo "echo \n===== ALLE THREADS =====\n"
        echo "thread apply all bt 25"
        echo "echo \n===== REGISTER =====\n"
        echo "info registers rip rsp"
        echo "echo \n===== GELADENE BIBLIOTHEKEN (gst/decklink/nvidia/gl) =====\n"
        echo "info sharedlibrary"
        echo "kill"
        echo "quit"
    } > "$cmds"
    # gdb ohne AppImage-LD_LIBRARY_PATH starten: gebündelte libreadline/libstdc++ passen nicht zum
    # System-gdb ("symbol lookup error: rl_eof_found" → Exit 1 nach 0s → Crash-Schleife).
    env -u LD_LIBRARY_PATH gdb -batch -x "$cmds" "${APPDIR}/usr/bin/node" > "$bt_file" 2>&1
    rm -f "$cmds"
    if   grep -qE 'exited normally' "$bt_file"; then return 0
    elif grep -qE '\[Inferior 1 \(process [0-9]+\) exited with code' "$bt_file"; then
        local c; c="$(grep -oE 'exited with code [0-9]+' "$bt_file" | tail -n1 | grep -oE '[0-9]+$')"
        return $(( 10#${c:-1} & 255 ))
    elif grep -qE 'terminated with signal SIG(INT|TERM|HUP)' "$bt_file"; then return 130   # vom Benutzer beendet, kein Crash
    elif grep -qE 'SIGSEGV|SIGBUS|SIGILL|SIGFPE'  "$bt_file"; then return 139
    elif grep -qE 'SIGABRT' "$bt_file"; then return 134
    fi
    return 1
}

while true; do
    echo "=== AppRun: Start $(date -Is) (crashes=${_CRASH_COUNT} safe-mode=${_SAFE_MODE}) ===" >> "$LOG_FILE"
    set +e

    if [[ "$_BROWSER_OPENED" -eq 0 ]]; then
        _BROWSER_OPENED=1
        ( sleep 3 && xdg-open "http://localhost:${_PORT}" ) &>/dev/null &
    fi

    _T_START=$SECONDS
    export PC_SAFE_MODE="$_SAFE_MODE" PC_CRASH_COUNT="$_CRASH_COUNT"
    _GDB_BT=""
    if command -v gdb &>/dev/null && [[ "${PC_GDB:-1}" != "0" ]]; then
        _GDB_BT="${WORK_DIR}/diagnostics/gdb-backtrace-$(date +%Y%m%d-%H%M%S).txt"
        echo "[AppRun] Starte Node unter gdb (Backtrace bei Absturz → ${_GDB_BT})"
        _run_node_gdb "$_GDB_BT" "$@"
        NODE_EXIT=$?
    else
        "${APPDIR}/usr/bin/node" \
            --require "${APPDIR}/app/appimage_bootstrap.js" \
            "${APPDIR}/app/server.js" \
            "$@" >> "$LOG_FILE" 2>&1
        NODE_EXIT=$?
    fi
    _UPTIME=$(( SECONDS - _T_START ))
    set -e
    echo "=== AppRun: Node beendet, Exit-Code=${NODE_EXIT} nach ${_UPTIME}s $(date -Is) ===" >> "$LOG_FILE"

    if [[ "$NODE_EXIT" -eq 0 ]]; then
        echo "[AppRun] Geordneter Shutdown — beende."
        break
    fi

    if [[ "$NODE_EXIT" -eq 129 || "$NODE_EXIT" -eq 130 || "$NODE_EXIT" -eq 143 ]]; then
        echo "[AppRun] Vom Benutzer/System beendet (Signal, Exit ${NODE_EXIT}) — kein Neustart."
        break
    fi

    if [[ "$NODE_EXIT" -eq 75 ]]; then
        echo "[AppRun] Neustart angefordert (Exit 75) — Crash-Zähler zurückgesetzt."
        _CRASH_COUNT=0; _SAFE_MODE=0
        continue
    fi

    # Crash-Schleife erkennen: Läufe, die >60s stabil waren, setzen den Zähler zurück
    if (( _UPTIME >= 60 )); then _CRASH_COUNT=1; else _CRASH_COUNT=$(( _CRASH_COUNT + 1 )); fi
    if   (( _CRASH_COUNT >= 3 )); then _SAFE_MODE=2
    elif (( _CRASH_COUNT >= 2 )); then _SAFE_MODE=1
    fi

    echo "[AppRun] Abnormaler Exit (${NODE_EXIT}) — sammle Diagnose-Report..."
    if [[ -x "${APPDIR}/app/scripts/collect-crash-diagnostics.sh" ]]; then
        GDB_BACKTRACE_FILE="$_GDB_BT" PC_SAFE_MODE_NEXT="$_SAFE_MODE" PC_CRASH_COUNT_NEXT="$_CRASH_COUNT" \
            "${APPDIR}/app/scripts/collect-crash-diagnostics.sh" "$NODE_EXIT" "$LOG_FILE" "$WORK_DIR" || true
    fi
    _DELAY=$(( _CRASH_COUNT <= 1 ? 3 : _CRASH_COUNT <= 3 ? 5 : 15 ))
    echo "[AppRun] Neustart in ${_DELAY}s (Crash #${_CRASH_COUNT}, Safe-Mode ${_SAFE_MODE}) — Diagnose: ${WORK_DIR}/diagnostics/latest-crash.txt"
    sleep "$_DELAY"
done
APPRUN
chmod +x "${APPDIR}/AppRun"

# ── 12. Bootstrap-Modul ───────────────────────────────────────────────────────
cat > "${APP_SRC}/appimage_bootstrap.js" <<'JS'
'use strict';
const path = require('path');
const fs   = require('fs');
const workDir = path.join(
    process.env.XDG_DATA_HOME || path.join(process.env.HOME, '.local', 'share'),
    'pipeline-controller'
);
const settingsPath = path.join(workDir, 'settings.json');
if (fs.existsSync(settingsPath)) {
    const Module = require('module');
    const _orig = Module._resolveFilename.bind(Module);
    Module._resolveFilename = function(request, parent, isMain, options) {
        if (request.endsWith('settings.json') && !request.startsWith(workDir)) {
            return settingsPath;
        }
        return _orig(request, parent, isMain, options);
    };
}
JS

# ── 13. AppImage bauen ────────────────────────────────────────────────────────
log "AppImage wird gebaut..."
OUTPUT="${RELEASES_DIR}/${APPNAME}-${APPVER}-${ARCH}.AppImage"

ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL" --verbose "$APPDIR" "$OUTPUT" 2>&1

log "─────────────────────────────────────────────────"
log "Fertig:   ${OUTPUT}"
log "Größe:    $(du -sh "$OUTPUT" | cut -f1)"
log "Temp-Dir: ${BUILD_DIR} (kann gelöscht werden)"
log "Start:    ${APPNAME}-${APPVER}-${ARCH}.AppImage"
log "Konfig:   ~/.local/share/pipeline-controller/"
log "─────────────────────────────────────────────────"

# ── Git-Tag & GitHub Release ──────────────────────────────────────────────────
_GIT_DIR="${SCRIPT_DIR}"
_TAG="v${APPVER}"
echo ""
echo "┌─────────────────────────────────────────────────────────────┐"
echo "│  Release-Tag                                                 │"
echo "├─────────────────────────────────────────────────────────────┤"
printf "│  Git-Tag %-51s │\n" "${_TAG} erstellen + package.json committen?"
echo "│  (Nur sinnvoll wenn kein weiteres Build-Artefakt folgt)     │"
echo "└─────────────────────────────────────────────────────────────┘"
# Env-Var überschreibt die Abfrage: TAG_RELEASE=1 (ja) / TAG_RELEASE=0 (nein)
if [[ -n "${TAG_RELEASE:-}" ]]; then
    [[ "${TAG_RELEASE}" == "1" ]] && _TAG_ANS="j" || _TAG_ANS="n"
elif [[ -t 0 ]]; then
    read -r -p "  Git-Tag + Commit erstellen? [J/n]: " _TAG_ANS
else
    _TAG_ANS="n"
    echo "  Nicht-interaktiv (kein TTY) — Tag/Commit wird übersprungen (TAG_RELEASE=1 zum Erzwingen)"
fi
if [[ "${_TAG_ANS,,}" != "n" ]]; then
    # Commit package.json version bump (staged only if modified)
    if git -C "${_GIT_DIR}" diff --quiet HEAD -- package.json 2>/dev/null; then
        log "package.json bereits committed — kein Commit nötig"
    else
        git -C "${_GIT_DIR}" add package.json
        git -C "${_GIT_DIR}" commit -m "chore: release ${_TAG}"
        log "package.json committed"
    fi
    # Create annotated tag
    if git -C "${_GIT_DIR}" tag --list | grep -qx "${_TAG}"; then
        log "Tag ${_TAG} existiert bereits — übersprungen"
    else
        git -C "${_GIT_DIR}" tag -a "${_TAG}" -m "Release ${_TAG}"
        log "Tag ${_TAG} erstellt"
    fi
    # Env-Var überschreibt die Abfrage: PUSH_RELEASE=1 (ja) / PUSH_RELEASE=0 (nein)
    if [[ -n "${PUSH_RELEASE:-}" ]]; then
        [[ "${PUSH_RELEASE}" == "1" ]] && _PUSH_ANS="j" || _PUSH_ANS="n"
    elif [[ -t 0 ]]; then
        read -r -p "  Tag + Commit pushen? [J/n]: " _PUSH_ANS
    else
        _PUSH_ANS="n"
        echo "  Nicht-interaktiv (kein TTY) — Push wird übersprungen (PUSH_RELEASE=1 zum Erzwingen)"
    fi
    if [[ "${_PUSH_ANS,,}" != "n" ]]; then
        git -C "${_GIT_DIR}" push
        git -C "${_GIT_DIR}" push origin "${_TAG}"
        log "Gepusht"
    fi
    echo ""
    log "GitHub Release erstellen (nach 'gh auth login'):"
    echo "  gh release create ${_TAG} \\"
    echo "    '${OUTPUT}' \\"
    echo "    --title '${APPNAME} ${APPVER}' \\"
    echo "    --notes 'Release ${APPVER}'"
fi
rm -f "${_VER_LOCK}"
