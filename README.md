<div align="center">

# Pipeline Controller

**GStreamer broadcast playout for Linux: a channel-in-a-box you run from the browser.**

[![CI](https://github.com/infantilo/pipeline-controller/actions/workflows/ci.yml/badge.svg)](https://github.com/infantilo/pipeline-controller/actions/workflows/ci.yml)
![Node.js](https://img.shields.io/badge/Node.js-18%2B-339933?logo=node.js&logoColor=white)
![GStreamer](https://img.shields.io/badge/GStreamer-1.22%2B-FF6600)
![Platform](https://img.shields.io/badge/Platform-Linux%20x86__64-blue)
![oGraf](https://img.shields.io/badge/Graphics-EBU%20oGraf-7c5cbf)
[![License: MIT](https://img.shields.io/badge/License-MIT-3dba6f)](LICENSE)

[Quick start](#-quick-start) · [Features](#-features) · [Architecture](#-architecture) · [API](#-rest-api--events) · [Documentation](#-documentation) · [Screenshots](#-screenshots)

<img width="1916" alt="Pipeline Controller web interface" src="https://github.com/user-attachments/assets/f9bc5029-6728-4ee6-a862-adfd785fc9a1" />

</div>

Pipeline Controller plays out a TV channel on a single Linux machine: playlist, video/audio mixing, HTML5 graphics, live sources and SDI/IP outputs, built for 24/7 operation and controlled through a web UI (English / German, light / dark).

---

## ✨ Features

| Area | What you get |
|---|---|
| 📋 **Playlist** | Transitions (cut, V-fade, cut-fade, fade-cut, X-fade), event children, transition timing warnings, DST-safe scheduling, as-run logs |
| 🎬 **Playout** | Configurable number of independent players (MXF, MP4, MOV, TS, …), compositor and video switcher, DVE / squeeze with chroma key |
| 🔊 **Audio** | Multiple audio groups, channel matrices, 5.1 up/downmix, EBU R128 loudness, voiceover with ducking |
| 🛟 **Audio resilience** | Preset fallback chains and per-track silence detection that hot-swaps routing without interrupting playout |
| 🎨 **Graphics** | EBU oGraf HTML5 engine (Puppeteer/Chromium) with live playlist variables |
| 📡 **Inputs** | Files, stills, network streams (e.g. RTSP), DeckLink, SMPTE ST 2110 (Intel MTL), DMF/MXL shared-memory flows |
| 📤 **Outputs** | Additional downconverted outputs: RTMP, SRT, UDP, file, DeckLink SDI/HDMI, SMPTE ST 2110 (Intel MTL) |
| 🧩 **Operation** | Asset panel for one-click breaks with auto-return, counter strip for time-critical events, manual recording |
| 🎛️ **Control** | Stream Deck via WebHID (Chrome/Edge, needs `localhost` or HTTPS), REST API, Server-Sent Events |
| 📺 **Multi-channel** | Supervisor with dashboard, one isolated process per channel, ChannelBus triggers across channels and hosts |
| 🔐 **Security** | Optional Bearer-token login with roles, audit log, HTTPS |
| 🕐 **Timing** | PTP clock support (IEEE 1588 / SMPTE 2110) |

---

## 🚀 Quick start

After starting, open **http://localhost:3000**.

### Installer package (recommended for production)

Download the package from [Releases](https://github.com/infantilo/pipeline-controller/releases), then:

```bash
tar -xzf PipelineController-<version>.tar.gz
cd PipelineController-<version>
bash install.sh          # never with sudo

bash ~/pipeline-controller/start.sh
# or, if enabled during installation:
systemctl --user start pipeline-controller
```

The installer checks Node.js and the required GStreamer plugins, installs missing dependencies through `apt-get`, creates the runtime directories and adapts `settings.json` to the machine.

### AppImage

```bash
chmod +x PipelineController-x86_64.AppImage
./PipelineController-x86_64.AppImage --appimage-extract
cd squashfs-root && ./AppRun
```

> [!IMPORTANT]
> Extract the AppImage instead of running it directly. The graphics engine (Chromium) cannot run from a FUSE mount.

### From source

```bash
sudo apt install build-essential libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev \
  gstreamer1.0-{tools,plugins-base,plugins-good,plugins-bad,plugins-ugly,libav,x,alsa,gl} \
  pulseaudio

git clone https://github.com/infantilo/pipeline-controller.git
cd pipeline-controller
npm install
npm start
```

See [INSTALL.md](INSTALL.md) for a step-by-step guide (German).

### Several channels on one host

```bash
node supervisor.js channels.json
```

The dashboard at **http://localhost:3099** lists all channels, each with its own port and data directory.

### Requirements

| Component | Requirement |
|---|---|
| OS | Linux x86_64, kernel ≥ 5.4 (Debian 12 / Ubuntu 22.04 recommended) |
| Node.js | ≥ 18 |
| GStreamer | ≥ 1.22, including `plugins-bad` |
| Display | X11 for `ximagesink` (use `fakesink` when headless) |
| Audio | PulseAudio (recommended) or ALSA |
| RAM | ≥ 2 GB (4 GB recommended) |
| Python 3 | Only for the Marina Sync plugin |

---

## 🏗️ Architecture

```mermaid
flowchart TB
    operator(["Operator<br/>Web UI · Stream Deck"])
    external(["Automation<br/>REST clients"])

    subgraph control["Control · Node.js"]
        server["server.js<br/>REST + SSE"]
        playlist["PlaylistEngine<br/>+ TransitionEngine"]
        media["MediaLibrary<br/>+ MediaAnalyzer"]
        plugins["PluginHost"]
        bus["ChannelBus"]
    end

    subgraph pipelines["Media · GStreamer via gst-kit"]
        players["PlayerPipeline × n"]
        grafix["GrafixEngine<br/>oGraf / Chromium"]
        voice["VoiceoverEngine"]
        master["MasterPipeline<br/>compositor · switcher · AudioRouter"]
        record["RecordEngine"]
        outputs["OutputEngine"]
    end

    workers["Plugin processes"]
    air[/"Program video + audio"/]
    extra[/"RTMP · SRT · UDP · file<br/>DeckLink · ST 2110"/]

    operator --> server
    external --> server
    server --> playlist
    server --> media
    server --> plugins
    server <--> bus
    plugins -- "fork()" --> workers
    playlist --> players
    server --> grafix
    server --> voice
    players -- "inter video/audio" --> master
    grafix --> master
    voice --> master
    master --> air
    master --> record
    master -- "inter channels" --> outputs
    outputs --> extra
```

An interactive, AI-generated code map with links into the source is available on **[GitDiagram](https://gitdiagram.com/infantilo/pipeline-controller)**.

<details>
<summary><b>GStreamer element graph of the master pipeline</b></summary>

<br/>

![Master pipeline element graph](docs/pipeline-graph.svg)

</details>

---

## 🎨 oGraf graphics

Graphics follow the **[EBU oGraf](https://ograf.ebu.io)** standard and can pull live data from the playlist. Variables are resolved when the graphic goes on air:

```
{{next[class(movie)]:title}}                  → title of the next movie
{{next[title(News)]:starttime|unixms}}        → countdown target in Unix ms
{{current:classifcolor}}                      → accent color of the current event
{{next2[class(movie)]:starttime|HH:MM}}       → start time of the movie after next
```

Numeric formats (`unix`, `unixms`, `countdown`, `countdownms`) return real numbers, and the UI includes a builder for these expressions.

---

## 🔌 Plugins

Each plugin runs in its **own child process**, so a crashing plugin does not take down playout. Plugins can also add their own Stream Deck pages.

| Plugin | Purpose |
|---|---|
| 📁 File Transfer Manager | FTP/FTPS/local transfer and cache management |
| 🎛️ Broadcast Controller | Control external routers (SW-P-08, EVS Cerebrum, HTTP, TCP) |
| 📺 SCTE-35 Cue Generator | Splice cues as MPEG-TS/UDP from playlist events or manual trigger |
| 🛥️ Marina Sync | Playlist sync from Pebble Beach Marina (`.mpl` watchfolder, on-air resume) |
| 📡 SNMP Monitor | Monitor broadcast devices (SNMP v1/v2c/v3) |
| 💬 Subtitle FAB | Live subtitle control via FAB Subtitle Server |

---

## 📡 REST API & events

```bash
# Start the master pipeline
curl -X POST http://localhost:3000/api/master/start

# Cue a clip
curl -X POST http://localhost:3000/api/player/cue \
  -H "Content-Type: application/json" \
  -d '{"slotId":"player1","file":"news.mxf","som":"00:00:00:00","eom":"00:05:30:00"}'

# Show a graphic
curl -X POST http://localhost:3000/api/grafik/show \
  -H "Content-Type: application/json" \
  -d '{"template":"lower-third","data":{"headline":"Max Mustermann"}}'
```

```javascript
const es = new EventSource('http://localhost:3000/events');
es.addEventListener('audio-level', e => {
  const { levels } = JSON.parse(e.data);
  // { "pgm-stereo": { rms: -18.5, peak: -14.2 }, ... }
});
```

---

## 🔐 Security

Authentication is **disabled by default**. Enable it under **Settings → Users** before exposing the system to an untrusted network.

| Role | Access |
|---|---|
| `admin` | Everything, including users and settings |
| `editor` | Playlist, media library, plugins |
| `grafiker` | Graphics only (templates, take/out, hotkeys) |
| `viewer` | Read-only live state |

Logins and write operations go to a JSONL audit log. Passwords are stored as SHA-256 hashes.

HTTPS can run in parallel to HTTP, configured in `settings.json` or through the environment:

```bash
HTTPS_KEY=/path/to/key.pem HTTPS_CERT=/path/to/cert.pem HTTPS_PORT=3443 node server.js
```

---

## 🛠️ Development

```bash
npm test             # node:test suite
npm run start:debug  # server with debug output
npm run probe        # probe script
```

```
server.js            Main server (one process = one channel)
supervisor.js        Multi-channel supervisor and dashboard
ui.html              Web interface
streamdeck.js        Stream Deck WebHID control
lib/                 Playout, audio, graphics, output and device modules
plugins/             Plugins
templates/grafik/    oGraf templates
scripts/             Build, install and diagnostic scripts
test/                Tests
```

Built with [GStreamer](https://gstreamer.freedesktop.org/), [Node.js](https://nodejs.org/), [gst-kit](https://www.npmjs.com/package/gst-kit), [Puppeteer](https://pptr.dev/) and [basic-ftp](https://www.npmjs.com/package/basic-ftp).

---

## 📚 Documentation

The full manual is [`HANDBUCH.html`](HANDBUCH.html) (German). Open it locally in a browser, because GitHub only shows its source.

| Topic | Manual anchor |
|---|---|
| Getting started, installer | `#start`, `#installation-installer` |
| Audio configuration and resilience | `#audio-config`, `#audio-resilience` |
| oGraf templates and variables | `#ograf-templates`, `#ograf-playlist-vars` |
| Outputs, DMF/MXL, DVE | `#zusatz-ausgaenge`, `#dmf-mxl`, `#dve-squeeze` |
| Multi-channel and ChannelBus | `#multi-channel-supervisor`, `#multi-channel-bus` |
| Users, HTTPS, REST API | `#user-management`, `#https`, `#api` |
| Plugin development | `#plugin-entwicklung` |
| Troubleshooting | `#fehlerbehebung` |

---

## 📸 Screenshots

<table>
<tr>
<td align="center" valign="top"><b>Event editor</b><br/><img width="320" alt="Playlist event editor" src="https://github.com/user-attachments/assets/4281aa6a-8391-435c-bfec-1dc6e6dc6220" /></td>
<td align="center" valign="top"><b>Players</b><br/><img width="200" alt="Player section" src="https://github.com/user-attachments/assets/ea0bf14c-b56f-4ad9-845b-b07af7c0be50" /></td>
</tr>
<tr>
<td align="center" valign="top" colspan="2"><b>oGraf editor</b><br/><img width="700" alt="oGraf editor" src="https://github.com/user-attachments/assets/67629939-7135-47d0-b4ff-e318ab029da4" /></td>
</tr>
<tr>
<td align="center" valign="top"><b>Manual record</b><br/><img width="320" alt="Manual record" src="https://github.com/user-attachments/assets/89aad0e5-d080-4364-a050-5d13aac7ade6" /></td>
<td align="center" valign="top"><b>Assets</b><br/><img width="200" alt="Asset panel" src="https://github.com/user-attachments/assets/3b94c769-3cca-42e2-af55-3487b8180506" /></td>
</tr>
</table>

---

## 🐛 Bugs & feature requests

Please use [GitHub Issues](https://github.com/infantilo/pipeline-controller/issues) and include:

- Linux distribution and version
- `gst-launch-1.0 --version` and `node --version`
- Output of `GST_DEBUG=*:2 node server.js 2> gst_debug.log`
- Relevant parts of `settings.json` (paths, video/audio sinks)

---

## 📄 License

[MIT](LICENSE). Third-party components keep their own licenses.

> [!NOTE]
> `gst-plugins-bad` and `gst-plugins-ugly` contain decoders for patent-encumbered formats (H.264, MPEG-2, AC-3, DTS). Commercial use of these codecs may require license fees.
