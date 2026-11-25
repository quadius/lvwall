--!nonstrict
-- lvwall — headless service. The single owner of the mpvpaper process and of the
-- wallpaper state.
--
-- How a switch stays seamless (and starts animating right away):
--   * Noctalia's own wallpaper surface is never hidden (re-showing it replays its
--     startup animation from grey). mpvpaper draws above it instead.
--   * Leaving a video: mpv freezes and captures the exact frame on screen. That
--     frame goes to Noctalia, immediately followed by the next wallpaper. A new
--     Noctalia transition starts from the previous *target*, so the animation
--     runs from the exact frozen frame. The frozen video is removed ~0.1 s later,
--     once Noctalia has loaded both images, revealing the running animation.
--   * Entering a video: Noctalia animates to the video's first frame (a
--     screen-sized poster made by mpv); mpvpaper starts paused on that same
--     frame right as the animation ends, then plays.
--
-- Commands arrive from the panel/widget (state "command") and over IPC:
--   noctalia msg plugin quadius/lvwall:service all <set|toggle|freeze|play|restore|pick> [path]

local C = require("./common.luau")

noctalia.setUpdateInterval(2000)

-- ── Paths & persistent state ─────────────────────────────────────────────────

local DATA_DIR = noctalia.pluginDataDir() or (C.HOME .. "/.local/state/lvwall")
local STATE_FILE = DATA_DIR .. "/state.json"
local SOCK = C.SOCK
-- Matches only our mpvpaper (anchored, so the shell running pkill never matches itself).
local PROC_PATTERN = "^mpvpaper .*input-ipc-server=" .. SOCK

local RECENT_MAX = 12
local READY_DEADLINE_MS = 6000
local JOB_TIMEOUT_MS = 30000
local HEALTH_INTERVAL_MS = 10000
local RESTART_WINDOW_MS = 5 * 60 * 1000
local RESTART_MAX = 3

-- mode: "live" (video playing) | "still"; frozen: the still is a frame captured
-- from the video (freeze), not an image the user picked.
local st = { mode = "still", frozen = false, video = nil, image = nil, recent = {} }

local available = false
local missing = {}
local busy = false
local queued = nil -- { action=, path= } waiting for the current job
local jobStartedAt = 0
-- Bumped for every job; a callback from an older job sees a stale value and stops.
local generation = 0
-- Set while the current job only waits for Noctalia's animation (nothing
-- launched yet); calling it abandons the job so a new request starts at once.
local cancelWait = nil
local lastHealthCheck = 0
local restarts = {} -- nowMs() of recent watchdog restarts

local function ms(t0) return math.floor(noctalia.nowMs() - t0) end

local function debug(msg)
  if noctalia.getConfig("debug") == true then
    noctalia.log("lvwall: " .. msg)
  end
end

local function persist()
  local encoded = noctalia.json.encode(st)
  if encoded then noctalia.writeFile(STATE_FILE, encoded) end
end

local function loadState()
  local content = noctalia.readFile(STATE_FILE)
  if type(content) ~= "string" or content == "" then return end
  local decoded = noctalia.json.decode(content)
  if type(decoded) ~= "table" then return end
  st.mode = decoded.mode == "live" and "live" or "still"
  st.frozen = decoded.frozen == true
  st.video = type(decoded.video) == "string" and decoded.video or nil
  st.image = type(decoded.image) == "string" and decoded.image or nil
  if type(decoded.recent) == "table" then
    for _, p in ipairs(decoded.recent) do
      if type(p) == "string" then table.insert(st.recent, p) end
    end
  end
end

local function publish()
  noctalia.state.set("mode", st.mode)
  noctalia.state.set("frozen", st.frozen)
  noctalia.state.set("video", st.video or "")
  noctalia.state.set("image", st.image or "")
  noctalia.state.set("recent", st.recent)
  noctalia.state.set("busy", busy)
  noctalia.state.set("available", available)
  noctalia.state.set("missing", table.concat(missing, ", "))
end

local function remember(path)
  local list = { path }
  for _, p in ipairs(st.recent) do
    if p ~= path and #list < RECENT_MAX then table.insert(list, p) end
  end
  st.recent = list
end

-- ── Async helpers ────────────────────────────────────────────────────────────

local q = C.shellQuote
local EMPTY = { exitCode = -1, stdout = "", stderr = "", timedOut = false }

local function run(cmd, cb, timeoutMs)
  noctalia.runAsync(cmd, function(result)
    if cb then cb(result or EMPTY) end
  end, timeoutMs or 10000)
end

local function after(delayMs, fn)
  if delayMs <= 0 then fn() return end
  run({ "sleep", string.format("%.3f", delayMs / 1000) }, function() fn() end, delayMs + 5000)
end

-- Send one or more mpv IPC commands (each a JSON-able array) in one round trip.
local function mpvCmd(commands, cb)
  local quoted = {}
  for _, c in ipairs(commands) do
    table.insert(quoted, q(noctalia.json.encode({ command = c }) or "{}"))
  end
  -- printf repeats its format for every argument: one JSON command per line.
  run("printf '%s\\n' " .. table.concat(quoted, " ") ..
    " | socat -t 1 - UNIX-CONNECT:" .. q(SOCK) .. " 2>/dev/null",
    function(result) if cb then cb(result) end end, 4000)
end

local function mpvGet(prop, cb)
  mpvCmd({ { "get_property", prop } }, function(r)
    local reply = noctalia.json.decode((r.stdout or ""):match("[^\n]+") or "")
    cb(type(reply) == "table" and reply.error == "success" and reply.data or nil)
  end)
end

-- Noctalia's transition length, used to time the video launch.
local function transitionMs()
  local v = tonumber(noctalia.getSetting("wallpaper.transition_duration"))
  if not v or v < 0 then v = 1500 end
  return math.floor(v)
end

-- mpvpaper needs ~0.3 s from launch until it is on screen.
local function launchLeadMs()
  return tonumber(noctalia.getConfig("launch_lead_ms")) or 300
end

-- ── mpvpaper process ─────────────────────────────────────────────────────────

local function videoRunning(cb)
  run({ "pgrep", "-f", "--", PROC_PATTERN }, function(r) cb(r.exitCode == 0) end, 3000)
end

-- SIGKILL: the surface disappears at once and mpvpaper has nothing to save.
local function killVideo(cb)
  run("pkill -9 -f -- " .. q(PROC_PATTERN) ..
    "; i=0; while [ $i -lt 50 ] && pgrep -f -- " .. q(PROC_PATTERN) .. " >/dev/null; do i=$((i+1)); sleep 0.01; done" ..
    "; rm -f " .. q(SOCK), function()
      if noctalia.getConfig("stacking") == "hide" then
        for _, o in ipairs(noctalia.outputs()) do noctalia.setWallpaperEnabled(o.name, true) end
      end
      if cb then cb() end
    end, 5000)
end

local function mpvOptions()
  local opts = { "loop-file=inf", "panscan=1.0", "keep-open=yes", "pause=yes", "input-ipc-server=" .. SOCK,
    "screenshot-jpeg-quality=90" }
  if noctalia.getConfig("mute") ~= false then table.insert(opts, "no-audio") end
  local hw = noctalia.getConfig("hwdec") or "vaapi"
  if hw == "vaapi" then
    -- Never probe CUDA: it wakes a sleeping NVIDIA dGPU and stalls startup ~2.5 s.
    table.insert(opts, "hwdec=vaapi")
    table.insert(opts, "gpu-hwdec-interop=vaapi")
  elseif hw == "auto" then
    table.insert(opts, "hwdec=auto-safe")
  else
    table.insert(opts, "hwdec=no")
  end
  local extra = noctalia.getConfig("mpv_options")
  if type(extra) == "string" and extra ~= "" then table.insert(opts, extra) end
  return table.concat(opts, " ")
end

local function mpvpaperFlags()
  local mode = noctalia.getConfig("auto_pause") or "full"
  if mode == "full" then return "-p -a FULL " end
  if mode == "max" then return "-p -a MAX " end
  return ""
end

local function reportStartFailure(src)
  run("ldd \"$(command -v mpvpaper)\" 2>/dev/null | grep -q 'not found'", function(r)
    if r.exitCode == 0 then
      noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.broken_libs"))
    else
      noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.start_failed", { file = C.basename(src) }))
    end
  end)
end

-- Start the video paused on its first frame (identical to the poster Noctalia is
-- showing), wait until it is on screen, then let it play.
local function startVideo(src, cb)
  local t0 = noctalia.nowMs()
  noctalia.mkdirAll(C.RUN)
  noctalia.runAsync("exec setsid -f mpvpaper " .. mpvpaperFlags() .. "-o " .. q(mpvOptions()) ..
    " '*' " .. q(src) .. " >/dev/null 2>&1")

  local function play()
    if noctalia.getConfig("stacking") == "hide" then
      for _, o in ipairs(noctalia.outputs()) do noctalia.setWallpaperEnabled(o.name, false) end
    end
    mpvCmd({ { "set_property", "pause", false } }, function()
      debug("video on screen after " .. ms(t0) .. " ms")
      cb(true)
    end)
  end

  -- One shell process polls mpv until its video output is configured.
  local probe = q('{"command":["get_property","vo-configured"]}')
  local tries = math.floor(READY_DEADLINE_MS / 25)
  run("i=0; while [ $i -lt " .. tries .. " ]; do " ..
    "[ -S " .. q(SOCK) .. " ] && printf '%s\\n' " .. probe .. " | socat -t 1 - UNIX-CONNECT:" .. q(SOCK) ..
    " 2>/dev/null | grep -q '\"data\":true' && exit 0; i=$((i+1)); sleep 0.02; done; exit 1",
    function(r)
      if r.exitCode == 0 then play() return end
      -- Not confirmed in time. If mpvpaper is alive, let it play anyway rather
      -- than leave it stuck paused; otherwise it failed to start.
      videoRunning(function(running)
        if running then
          debug("vo-configured not seen after " .. ms(t0) .. " ms; unpausing anyway")
          play()
        else
          debug("mpvpaper did not start for " .. src)
          killVideo(function()
            reportStartFailure(src)
            cb(false)
          end)
        end
      end)
    end, READY_DEADLINE_MS + 4000)
end

-- ── Stills ───────────────────────────────────────────────────────────────────

local function ensurePoster(src, cb)
  local poster = C.posterPath(src)
  if noctalia.fileExists(poster) then cb(poster) return end
  noctalia.mkdirAll(C.POSTERS)
  run(C.posterCmd(src, poster), function()
    cb(noctalia.fileExists(poster) and poster or nil)
  end, 30000)
end

local function cleanupStills(keep)
  local names = noctalia.listDir(C.STILLS)
  if type(names) ~= "table" then return end
  for _, name in ipairs(names) do
    local path = C.STILLS .. "/" .. name
    if path ~= keep and path ~= st.image then noctalia.removeFile(path) end
  end
end

-- Freeze the running video, capture exactly what is on screen and give it to
-- Noctalia (underneath). The frozen video stays on top; the caller sets the
-- next wallpaper right away and then calls handOff(). cb(frame | nil)
local function freezeAndCapture(cb)
  -- Our socket exists exactly while our mpvpaper runs (killVideo removes it),
  -- which is cheaper to check than spawning pgrep on the hot path.
  local function withVideo(fn)
    if noctalia.fileExists(SOCK) then fn(true) else fn(false) end
  end
  withVideo(function(running)
    if not running then cb(nil) return end
    noctalia.mkdirAll(C.STILLS)
    local frame = C.STILLS .. "/frame-" .. tostring(math.floor(noctalia.nowMs())) .. ".jpg"
    -- "window" = the frame as displayed: already scaled and cropped to the screen.
    mpvCmd({ { "set_property", "pause", true }, { "screenshot-to-file", frame, "window" } }, function()
      if not noctalia.fileExists(frame) then cb(nil) return end
      noctalia.setWallpaper(frame)
      cb(frame)
    end)
  end)
end

-- Remove the frozen video once Noctalia has the new images loaded: two
-- screen-sized JPEGs take ~25 ms each, plus a frame (setting, default 110 ms).
local function handOff(cb)
  local delay = tonumber(noctalia.getConfig("handoff_ms")) or 110
  after(delay, function() killVideo(cb) end)
end

-- Wait `delayMs` in a way a newer request can abandon. `abandon` runs instead
-- of `fn` if the job is preempted (it must finish the job).
local function preemptibleWait(delayMs, fn, abandon)
  local gen = generation
  cancelWait = function()
    cancelWait = nil
    abandon()
  end
  after(delayMs, function()
    if gen ~= generation or cancelWait == nil then return end
    cancelWait = nil
    fn()
  end)
end

-- Warm the page cache so a cold file does not stall mpv's first frame.
local function prefetch(src)
  noctalia.runAsync("head -c 100000000 " .. q(src) .. " >/dev/null 2>&1")
end

-- ── Actions (each calls done() exactly once) ─────────────────────────────────

local function notFound(path)
  noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.not_found", { file = C.basename(path) }))
end

local function applyLive(src, done)
  if not available then
    noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.missing", { deps = table.concat(missing, ", ") }))
    done()
    return
  end
  if not noctalia.fileExists(src) then notFound(src) done() return end
  local t0 = noctalia.nowMs()
  prefetch(src)
  -- Poster first (normally cached by the picker), so nothing waits after the freeze.
  ensurePoster(src, function(poster)
    freezeAndCapture(function(frame)
      if poster then noctalia.setWallpaper(poster) end
      local tTransition = noctalia.nowMs()
      debug("transition started after " .. ms(t0) .. " ms" .. (frame and " (from frozen frame)" or ""))
      local function launch()
        st.mode = "live"
        st.frozen = false
        st.video = src
        remember(src)
        cleanupStills(frame)
        persist()
        publish()
        local wait = poster and (transitionMs() - launchLeadMs() - ms(tTransition)) or 0
        preemptibleWait(wait, function()
          startVideo(src, function(ok)
            if not ok then
              st.mode = "still"
              st.image = poster or st.image
              persist()
            end
            debug("live switch done in " .. ms(t0) .. " ms")
            done()
          end)
        end, function()
          -- Abandoned before mpvpaper started: Noctalia shows (or is animating
          -- to) the poster, which is the honest state to leave behind.
          debug("live switch superseded after " .. ms(t0) .. " ms")
          st.mode = "still"
          st.frozen = true
          st.image = poster or st.image
          persist()
          done()
        end)
      end
      if frame then handOff(launch) else killVideo(launch) end
    end)
  end)
end

local function applyImage(src, done)
  if not noctalia.fileExists(src) then notFound(src) done() return end
  local t0 = noctalia.nowMs()
  freezeAndCapture(function(frame)
    noctalia.setWallpaper(src)
    debug("transition started after " .. ms(t0) .. " ms")
    local function finish()
      st.mode = "still"
      st.frozen = false
      st.image = src
      remember(src)
      cleanupStills(nil)
      persist()
      done()
    end
    if frame then handOff(finish) else killVideo(finish) end
  end)
end

-- Freeze on the exact frame showing and hand it to Noctalia.
local function freeze(done)
  local t0 = noctalia.nowMs()
  freezeAndCapture(function(frame)
    local function finish()
      st.mode = "still"
      st.frozen = true
      if frame then
        st.image = frame
      elseif st.video and noctalia.fileExists(C.posterPath(st.video)) then
        st.image = C.posterPath(st.video)
      end
      cleanupStills(frame)
      persist()
      debug("frozen in " .. ms(t0) .. " ms")
      done()
    end
    if frame then handOff(finish) else killVideo(finish) end
  end)
end

local function play(done)
  if st.video and noctalia.fileExists(st.video) then
    applyLive(st.video, done)
  else
    noctalia.notify(noctalia.tr("notify.title"), noctalia.tr("notify.no_video"))
    done()
  end
end

-- Login / Noctalia start: Noctalia restores the poster with its own startup
-- animation; slide the video in once that has played.
local function restore(done)
  if st.mode ~= "live" or not st.video or not available then done() return end
  if not noctalia.fileExists(st.video) then
    st.mode = "still"
    persist()
    notFound(st.video)
    done()
    return
  end
  local src = st.video
  -- Plugin reload/update: the video kept running; adopt it instead of restarting.
  mpvGet("path", function(path)
    if path == src then
      debug("adopted the running video")
      mpvCmd({ { "set_property", "pause", false } }, function() done() end)
      return
    end
    killVideo(function()
      ensurePoster(src, function(poster)
        local outputs = noctalia.outputs()
        local current = outputs[1] and noctalia.wallpaperPath(outputs[1].name) or nil
        if poster and current ~= poster then noctalia.setWallpaper(poster) end
        preemptibleWait(math.max(0, transitionMs() - launchLeadMs() + 200), function()
          startVideo(src, function(ok)
            if not ok then
              st.mode = "still"
              persist()
            end
            done()
          end)
        end, function() done() end)
      end)
    end)
  end)
end

-- ── Job queue: one change at a time; a newer request replaces a waiting one ──

local ACTIONS = {
  set = function(job, done)
    local raw = type(job.path) == "string" and job.path or ""
    local first = raw:sub(1, 1)
    if first ~= "/" and first ~= "~" then
      -- noctalia.expandPath would resolve it inside the plugin directory.
      noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.absolute_path", { path = raw }))
      done()
      return
    end
    local path = noctalia.expandPath(raw)
    if C.isVideo(path) then
      applyLive(path, done)
    elseif C.isImage(path) then
      applyImage(path, done)
    else
      noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.unsupported", { file = C.basename(path) }))
      done()
    end
  end,
  toggle = function(_job, done)
    if st.mode == "live" then freeze(done) else play(done) end
  end,
  freeze = function(_job, done) freeze(done) end,
  play = function(_job, done) play(done) end,
  restore = function(_job, done) restore(done) end,
}

local startJob

local function finishJob()
  busy = false
  publish()
  if queued then
    local job = queued
    queued = nil
    startJob(job)
  end
end

startJob = function(job)
  local action = ACTIONS[job.action]
  if not action then
    noctalia.log("lvwall: unknown action " .. tostring(job.action))
    return
  end
  busy = true
  generation += 1
  cancelWait = nil
  jobStartedAt = noctalia.nowMs()
  local token = jobStartedAt
  noctalia.state.set("busy", true)
  action(job, function()
    if busy and jobStartedAt == token then finishJob() end
  end)
end

local function enqueue(action, path)
  local job = { action = action, path = path }
  if not busy then
    startJob(job)
    return
  end
  queued = job
  -- The current job is only waiting for an animation: drop it, run this now.
  if cancelWait and action ~= "restore" then
    cancelWait()
  end
end

-- If mpvpaper dies while live (GPU reset, suspend, OOM), bring it back; give
-- up after RESTART_MAX crashes in RESTART_WINDOW_MS and fall back to the still.
local function checkHealth()
  videoRunning(function(running)
    if running or busy or st.mode ~= "live" or not st.video then return end
    local now = noctalia.nowMs()
    local recent = {}
    for _, t in ipairs(restarts) do
      if now - t < RESTART_WINDOW_MS then table.insert(recent, t) end
    end
    restarts = recent
    if #restarts >= RESTART_MAX then
      noctalia.log("lvwall: mpvpaper keeps exiting; staying on the still image")
      st.mode = "still"
      st.frozen = true
      persist()
      publish()
      noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.crashed"))
      return
    end
    table.insert(restarts, now)
    noctalia.log("lvwall: mpvpaper exited unexpectedly; restarting")
    enqueue("restore", nil)
  end)
end

function update()
  local now = noctalia.nowMs()
  -- Never stay "busy" forever if a callback got lost.
  if busy and now - jobStartedAt > JOB_TIMEOUT_MS then
    noctalia.log("lvwall: job timed out, recovering")
    finishJob()
    return
  end
  if not busy and st.mode == "live" and now - lastHealthCheck > HEALTH_INTERVAL_MS then
    lastHealthCheck = now
    checkHealth()
  end
end

-- ── Entry points ─────────────────────────────────────────────────────────────

function onIpc(event, payload)
  if event == "set" then
    if type(payload) == "string" and payload ~= "" then enqueue("set", payload) end
  elseif event == "pick" or event == "open" then
    noctalia.togglePanel("quadius/lvwall:picker")
  elseif ACTIONS[event] then
    enqueue(event, nil)
  else
    noctalia.log("lvwall: unknown IPC event " .. tostring(event))
  end
end

noctalia.state.watch("command", function(cmd)
  if type(cmd) ~= "table" or type(cmd.action) ~= "string" then return end
  if ACTIONS[cmd.action] then enqueue(cmd.action, cmd.path) end
end)

local lastOutputs = ""
local function outputKey()
  local names = {}
  for _, o in ipairs(noctalia.outputs()) do table.insert(names, o.name .. "@" .. o.width .. "x" .. o.height) end
  table.sort(names)
  return table.concat(names, ",")
end

function onOutputsChanged()
  local key = outputKey()
  if key == lastOutputs then return end
  lastOutputs = key
  -- A monitor came or went: relaunch so the video covers the new layout.
  if st.mode == "live" and st.video then
    after(500, function() enqueue("set", st.video) end)
  end
end

local function playbackSignature()
  return mpvpaperFlags() .. "|" .. mpvOptions() .. "|" .. tostring(noctalia.getConfig("stacking"))
end
local lastPlayback = ""

function onConfigChanged()
  -- Only playback options need a relaunch (not the picker folders, nor host
  -- settings such as the transition length).
  local sig = playbackSignature()
  if sig == lastPlayback then return end
  lastPlayback = sig
  if st.mode == "live" and st.video then enqueue("set", st.video) end
end

function onExit(_signal, reason)
  if reason == "reload" then return end
  -- Noctalia keeps showing the video's first frame underneath.
  noctalia.runAsync({ "pkill", "-9", "-f", "--", PROC_PATTERN })
end

-- ── Boot ─────────────────────────────────────────────────────────────────────

noctalia.mkdirAll(DATA_DIR)
noctalia.mkdirAll(C.RUN)
loadState()
lastOutputs = outputKey()
lastPlayback = playbackSignature()

for _, dep in ipairs({ "mpvpaper", "mpv", "socat" }) do
  if not noctalia.commandExists(dep) then table.insert(missing, dep) end
end
available = #missing == 0
if not available then
  noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.missing", { deps = table.concat(missing, ", ") }))
end

publish()

enqueue("restore", nil)
