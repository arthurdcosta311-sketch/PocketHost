# PocketHost

[![Build & Release](https://github.com/arthurdcosta311-sketch/PocketHost/actions/workflows/build.yml/badge.svg)](https://github.com/arthurdcosta311-sketch/PocketHost/actions/workflows/build.yml)

A web server in your pocket. PocketHost serves a folder of files over HTTP from
the iPhone itself, at `localhost` for the device and over Wi-Fi for everything
else on the network — and it ships with a full browser to look at the result.

## What it does

- **HTTP/1.1 server** built on Network.framework, bound to every interface.
  `GET` and `HEAD`, `index.html` resolution, folder listings, `301` redirects for
  folders without a trailing slash, `206` byte-range responses so video and audio
  seek properly, and a 40-entry live request log.
- **Any file type**: HTML, CSS, JavaScript, modules, JSON, WebAssembly, images,
  fonts, SVG, video, audio, PDF and more, with a MIME table in `MIMEType.swift`
  that also covers archives (`7z`, `rar`, `zst`, `dmg`, `iso`), office documents
  (`docx`, `xlsx`, `pptx`, `odt`, `epub`), camera raw and design files (`dng`,
  `cr2`, `psd`, `ai`), 3D models (`glb`, `gltf`, `fbx`, `dae`, `usdz`), MIDI,
  AIFF, `mpeg`, `vob`, `mxf`, keys and certificates, `sqlite`, `parquet`, `h5`,
  and `gpx`/`kml`/`fit` location data.
  Source, config and container files count too — `.json`, `.js`, `.ts`, `.css`,
  `.yml`, `.toml`, `.rs`, `.go`, `.tf`, `Dockerfile` and the rest are served with
  sensible types and open in the editor even when they carry no extension.
  Folders are just folders, whatever they are called (`assets`, `css`, `js`,
  `json` are all fine), and the new-file menu starts a page, stylesheet, script,
  Markdown file, SVG, YAML, Python, shell script, SQL file, WebVTT or HLS playlist
  from a fitting template.
- **Streaming sources**: HLS playlists and segments (`.m3u8`, `.ts`, `.m2ts`),
  DASH (`.mpd`, `.m4s`), fMP4, fragmented audio, subtitles, `.flv`, `.wmv`,
  `.wma` and the rest are served with their real content types, so a player
  recognises them. Byte ranges let it seek, and streaming manifests are always
  revalidated instead of cached for a minute. Pages that stream are scanned for
  `<source>`, `<track>`, `<img>` and poster URLs as well as scripts and styles.
- **API-friendly**: a folder answers as JSON when the request asks for it —
  `?format=json` or `Accept: application/json` — with each entry's name, path,
  size and modified date. Cross-origin preflights (`OPTIONS`) are answered for
  every path, and `Content-Range`, `Accept-Ranges`, `ETag` and `Content-Length`
  are exposed to cross-origin scripts, so a player or an API client can range
  request any file and read what came back.
- **Built-in site APIs**: `/api/health` reports server capabilities;
  `/api/proxy` fetches public HTTP(S) streams with range and referer passthrough,
  HLS playlist rewriting and SRT-to-WebVTT conversion; `/api/anilibria` resolves
  episodes to HLS. `/api/provider` remains an explicit `503` until a compatible
  provider resolver is available.
- **Embedded Node.js**: run a Node project from the hosted `www` folder on the
  iPhone. PocketHost provides Node.js Mobile 18.20.4 and installs the project's
  npm dependencies on the phone before it starts; its iOS V8 build has JIT
  disabled, and iOS still controls memory, background execution and process APIs.
  A project can be started from its entry file or from one of its `package.json`
  scripts, reads a `.env` into `process.env`, and restarts itself when a file
  changes.
- **Live reload**: with it turned on, a page the server hands out reloads itself
  as soon as anything under www changes, so an edit shows up on the device that
  has the page open without tapping reload.
- **A real browser engine**: WKWebView renders the hosted pages with
  JIT-compiled JavaScript, WebGL 2 on the GPU, WebAssembly, Web Workers and
  OffscreenCanvas. Its layer is set up for extended dynamic range, and served
  pages are told `dynamic-range-limit: no-limit`, so high dynamic range images and
  video are not tone-mapped down to SDR before they reach the screen.
- **Full-screen pages**: one tap hides the browser's own controls, the tab bar and
  the status bar, so a game or a video fills the screen; a small floating button
  brings the chrome back.
- **Files tab**: browse the hosted folder, import files or whole folders from the
  Files app, create files and folders, and edit text-based files in place. A
  `.zip` dropped in is unpacked into a folder named after it, so a site can be
  imported in one go. Assets — images, audio, video, PDFs, fonts, models — open
  in a Quick Look preview instead of the editor.
- **Shareable address**: the app shows the LAN URL and a QR code so another phone
  or a laptop can open the same site.
- **Reachable from anywhere**: asks the router for a TCP port mapping (NAT-PMP,
  then UPnP IGD) and falls back to the device's own global IPv6 address, then
  shows the internet-facing URL with a QR code. The mapping is renewed while the
  server runs and removed when it stops.
- **Published copy**: when no router will open a port, one button copies the
  hosted folder to GitHub and turns GitHub Pages on, so the site gets a permanent
  `https` address that works from anywhere without any network setup. Choose the
  account's own `username.github.io` site, which serves at the root of the
  address, or a named repository. `WebPublisher` does it over the GitHub REST API.
- **Your own domain**: publish the same folder to Netlify or Cloudflare Pages —
  both take a zip upload, both are free for static sites — and connect a domain
  you own to the deployment. The app lists the DNS records to create, then
  resolves the domain, follows its CNAME and asks it for a page, so you can see
  whether it is live yet.
- **Your sites, listed**: Settings reads every repository of the account that has
  GitHub Pages on. View opens one in the browser; Edit downloads its files into
  the hosted folder so you can change them here and publish them back.
- **Each account makes its own token**: the token is created on GitHub with the
  repo scope and kept in this phone's keychain, so nothing is shared between
  people using the app.
- **Bonjour**: advertises itself as an `_http._tcp` service on the network.
- **Web Crypto everywhere**: plain HTTP is not a secure context, so a shim gives
  every page a working `crypto.subtle` backed by the phone's own CryptoKit.
- **Never blocks the page**: if the chosen port is already taken the server walks
  up to the next free one, and the browser finishes a load on its own as soon as
  the listener is up instead of leaving a dead page behind.

## Where the files live

`Documents/www`, which is also visible in the Files app
(*On My iPhone › PocketHost › www*) because file sharing is enabled. Three sample
pages are seeded on first launch: a landing page, a WebGL shader demo, and a
capability lab that measures JIT throughput, WebAssembly, workers and viewport.

## Node.js projects

Add a `server.js` file to `Documents/www` (or enter another relative script path
in the Node.js card on the Server tab), then tap **Run**. PocketHost starts the
script inside its embedded Node.js runtime and sets `process.env.PORT` to an
available port; use that value in your server's `listen` call. A `package.json`
main entry is also accepted.

When the hosted folder has a `package.json`, **Run** installs its dependencies
first, so nothing has to be prepared on a computer. The installer is itself
JavaScript and runs inside the embedded engine, where Node's own `https`,
`zlib` and `fs` do the work:

- with a `package-lock.json` (v1, v2 or v3) it installs exactly the locked tree,
  at the locked paths;
- without one it resolves the graph from the registry — semver ranges, scoped
  packages, dist-tags, peer and optional dependencies — and hoists and nests the
  results the way npm does;
- every tarball is checked against its `sha512`/`sha1` integrity before it is
  unpacked, and kept in a content-addressed cache in the app's own storage, so a
  second install of the same versions needs no network;
- `node_modules/.bin` entries are linked, and `preinstall`, `install`,
  `postinstall` and the root `prepare` script run in process when their command
  is `node <file>` or `node -e`;
- dependencies that need another platform, a shell command, a git checkout or a
  native addon compiled with `node-gyp` are listed in the log instead of being
  run, since iOS does not allow spawning processes.

`node_modules` is managed by PocketHost: it is rewritten when `package.json` or
the lockfile changes, and an unchanged project starts without touching the
network. **Add package** searches the registry from the phone and writes the
package into `package.json` — `dependencies` by default, `devDependencies` when
asked — then installs it, the way `npm install <spec>` does. A spec can carry a
version or range (`ms@2.1.3`, `express@^4`), and a bare name takes the latest
release.

Three more things make a project workable from the phone alone:

- **`npm run`.** The Node card lists the scripts in the project's
  `package.json`, and picking one starts the project the way `npm run <name>`
  would. A script is honoured when its command is `node <file>`; anything else —
  a shell pipeline, a bundler — is reported with the command it found, since iOS
  does not allow spawning one.
- **`.env`.** A `.env` or `.env.local` in the hosted folder is read before the
  project starts and its values go into `process.env`, so keys and settings do
  not have to live in the code. Quoted values keep their spaces, `#` starts a
  comment, and `PORT` still comes from the app, because that is the port it
  reserved.
- **Restart on change.** With that switch on, the project restarts by itself
  when a file under www changes. Installed packages, `.git` and the app's own
  endpoints are skipped, and the watcher stands down for a few seconds after a
  restart so it does not chase its own tail.

**Create a starter project** writes a `package.json` and a small
dependency-free `server.js` into a hosted folder that has none — static files,
`/api/time` and `/api/echo` — so there is something to run and edit immediately.
A project that throws no longer takes the engine with it: an uncaught exception
or an unhandled rejection is written to the log and the runtime stays up.

## Live reload

Editing a page on a phone and then finding the tab you have open on a laptop is
the sort of loop that makes you stop editing. Settings → **Live reload pages**
closes it: every page the server hands out carries a small script that asks this
server once a second whether anything under www changed, and reloads itself when
it did.

The folder is fingerprinted by file count, size and modification date rather
than watched file by file, so a change is noticed within a second whether it was
made in the Files tab, dropped in from the Files app, or written by the hosted
Node project itself, and a big folder costs one scan for every page asking
rather than one per page. The polls are answered by the phone itself, kept out
of the request log, and the feature is off until you turn it on.

The runtime is Node.js Mobile 18.20.4 and is a single embedded engine per app
process. Its iOS V8 build starts with JIT disabled, and iOS does not permit general
child-process spawning. Calling `process.exit(code)` requests a graceful stop of the
hosted project and records its exit code; it does not terminate PocketHost or the
embedded engine, and it cannot interrupt JavaScript already executing in the call stack.
Background work may still be suspended or terminated by iOS. Stopping a project
asks its servers and timers to close, but does not stop the embedded engine itself.

## Publishing to your own domain

GitHub Pages gives a site an address; a domain of your own is what makes it a
site people remember. Settings → **Publish to your own domain** copies the hosted
folder to one of two hosts that accept a zip over HTTPS and serve it behind any
domain you connect:

- **Netlify** — create a personal access token at
  `app.netlify.com/user/applications#personal-access-tokens` and paste it once;
  PocketHost creates the site, uploads the folder as a deploy, waits for it to go
  live and sets the custom domain on it.
- **Cloudflare Pages** — create an API token with the *Cloudflare Pages: Edit*
  permission, and copy the account ID from the dashboard. PocketHost creates the
  project, uploads a deployment, waits for its stage to succeed and adds the
  domain to the project.

Both are free for static sites, both serve `https`, and both keep the domain
across redeploys, so publishing again is one tap. The tokens belong to the
account that made them and live in this phone's keychain.

Under **Your domain's DNS** the app lists the records to create where the domain's
DNS is managed — an `A` record to Netlify's address plus a `CNAME` for `www`, or a
`CNAME` to the `pages.dev` project for Cloudflare — each with a copy button. Then
**Check the domain** resolves it with the system resolver, follows its canonical
name, and asks it for a page over `https` and `http`, so you can see whether it
has propagated yet instead of guessing. Nothing about a domain is stored anywhere
but on this phone.

## Background hosting

iOS suspends a backgrounded app within seconds, which would drop every request.
PocketHost stays out of that suspended state with **low-power background location
updates** (the coarsest accuracy, 500 m movement filter, "While Using" permission)
plus a rolling background-task lease that is renewed every time a request is
served. No location is ever stored, used for anything, or sent anywhere — it
exists only to keep the listener alive.

Hosting therefore keeps answering with the screen off, until you tap **Stop
server** or iOS ends the app. The whole thing is switchable in Settings →
Background, along with whether the screen itself stays awake while hosting.

## Scratch projects

A Scratch 3 project (`.sb3`) runs in PocketHost without a computer:

- **Run in Scratch.** Tap an `.sb3` file in the Files tab, or **Run in Scratch**
  in its menu. The project is unpacked into a folder under `www/scratch`, and the
  player opens in the browser with the stage, the sprites, their costumes and
  sounds.
- **The blocks it runs.** Events (green flag, key presses, clicks, broadcasts),
  control (wait, repeat, forever, repeat until, if, if/else, wait until, stop),
  motion, looks (say, costumes, size, effects, layers), sound, sensing (ask and
  answer, keys, mouse, timer, date), operators, variables, lists and custom
  blocks with arguments. Clones are not made yet.
- **It is served from the phone.** The player is built into the app
  (`/.pockethost/scratch/`), and the project's files are served like any other
  folder, so nothing is downloaded from the internet.

## Releases

Every push builds an unsigned IPA on GitHub Actions and refreshes a rolling
**latest** release. Numbered releases are cut by pushing a `v*` tag or by
including a `[release vX.Y.Z]` marker in a commit message on `main`.

## Where the runtimes live

Nothing a page needs is kept on the phone. When a document is served,
`RuntimeScanner` works out what it pulls in — classic scripts, ES modules and
the modules they import, stylesheets and the fonts and images those reference,
`.wasm` binaries and worker scripts — and `CacheHints` adds a
`<link rel="preload">` (or `modulepreload`) for each one to the page's `<head>`.
The **connected device** downloads those files straight away, in parallel with
the page, and keeps them in its own HTTP cache.

The serving policy follows the same rule. Pages go out with
`Cache-Control: no-cache` plus `ETag` and `Last-Modified`, so an edit shows up
on the next load (as a `304 Not Modified` when nothing changed). Every other
file goes out with `public, max-age=60, stale-while-revalidate=86400`: the
client stores it, reuses it without asking for a minute, and after that shows its
own copy instantly while it revalidates in the background. The Server tab shows
how much the connected devices have kept. Turning **Cache files on connected
devices** off in Settings sends `no-store` for everything instead.

Files are streamed in chunks, so a multi-gigabyte one costs no more memory than a
small one: PocketHost puts **no ceiling** on what it serves, and nothing is
refused for its size. The Server tab reports the app's own memory footprint as a
readout.

Each connection gets its own queue, so a slow client or a long response does not
hold up other clients.

## Web Crypto

Browsers only expose `crypto.subtle` in a secure context, and PocketHost serves
plain HTTP over the network, so pages used to find it missing. Every HTML page is
now sent with a small shim script first (`/.pockethost/webcrypto.js`). Where the
browser already has real Web Crypto the script returns immediately; where it does
not, it fills in `crypto.subtle` and `crypto.randomUUID` and forwards each call to
`/.pockethost/crypto`, which does the work on the phone with CryptoKit: digests
(SHA-1, SHA-256, SHA-384, SHA-512), HMAC sign and verify, AES-GCM encrypt and
decrypt, and PBKDF2 and HKDF derivation. Key bytes only travel to this phone's own
server, and the results come back as the same `ArrayBuffer`s the real API returns.
A call goes out as a `POST`; if something between the page and the server blocks
one, the same request is retried as a `GET` with the payload in the query.

The capability lab in the seeded site runs a real SHA-256 through it and compares
the digest of the empty string with its known value, so a break in the chain shows
up as a failing row instead of silence.

The **on-device runner** exercises the site on the phone itself: every 15 seconds,
when no other machine has asked for anything recently, it GETs the entry page and
up to three same-origin links it finds there. Those runs are tagged, counted
separately and kept out of the shared request log, so the runtime stays warm
without a connected device driving it. It only ever issues GETs for documents and
assets — it never synthesises taps, keystrokes, controls or key maps, so anything
interactive still needs a real client.

## Limits worth knowing

- If location permission is denied, the server still runs while the app is on
  screen, and iOS may pause it shortly after you switch away.
- The address that reaches the internet comes from the router. It needs a router
  that speaks NAT-PMP or UPnP, or a device with a globally routable IPv6 address.
  A provider that puts the router behind its own NAT cannot be opened from inside,
  and PocketHost says so on the Server tab instead of pretending.
- **Publish to the web** is the way round that: it publishes a static copy to
  GitHub Pages, so it needs a GitHub token with the repo scope, only static files
  travel, and a published site is a snapshot until you publish again.

## Layout

    PocketHost/
      Server/       HTTP parsing, responses, MIME types, folder listings, network info
      Models/       File store, hosting store, browser model, sample site
      Views/        Server, Files, editor, browser and settings screens
      Scratch/      Scratch 3 projects (.sb3) and the player they run in
