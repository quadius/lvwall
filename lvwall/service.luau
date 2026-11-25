--!nonstrict
-- lvwall — headless service. The single owner of the mpvpaper process and of the
-- wallpaper state.
--
-- How a switch stays seamless:
--   * Noctalia's own wallpaper surface is never hidden (re-showing it replays its
--     startup animation from grey). mpvpaper draws above it instead.
--   * Entering a video: Noctalia animates to the video's first frame (a poster
--     made by mpv), mpvpaper starts paused on that same frame right as the
--     animation ends, then playback starts.
--   * Leaving a video: mpv freezes, its exact frame is captured and given to
--     Noctalia with a 100 ms transition (invisible, it is underneath the frozen
--     video), then the next transition starts and the video is removed.
--
-- Commands arrive from the panel/widget (state "command") and over IPC:
--   noctalia msg plugin quadius/lvwall:service all <set|toggle|freeze|play|restore> [path]

local C = require("./common.luau")

noctalia.setUpdateInterval(1000)

-- ── Paths & persistent state ─────────────────────────────────────────────────

local DATA_DIR = noctalia.pluginDataDir() or (C.HOME .. "/.local/state/lvwall")
local STATE_FILE = DATA_DIR .. "/state.json"
local PENDING_FILE = DATA_DIR .. "/pending_transition_ms"
local SOCK = C.SOCK
-- Matches only our mpvpaper (anchored, so the shell running pkill never matches itself).
local PROC_PATTERN = "^mpvpaper .*input-ipc-server=" .. SOCK

local st = { mode = "still", video = nil, image = nil }

local available = false
local missing = {}
local busy = false
local queued = nil        -- { action=, path= } waiting for the current job
local jobStartedAt = 0
local JOB_TIMEOUT_MS = 30000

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
  if type(decoded) == "table" then
    st.mode = decoded.mode == "live" and "live" or "still"
    st.video = type(decoded.video) == "string" and decoded.video or nil
    st.image = type(decoded.image) == "string" and decoded.image or nil
  end
end

local function publish()
  noctalia.state.set("mode", st.mode)
  noctalia.state.set("video", st.video or "")
  noctalia.state.set("image", st.image or "")
  noctalia.state.set("busy", busy)
  noctalia.state.set("available", available)
  noctalia.state.set("missing", table.concat(missing, ", "))
end

-- ── Async helpers ────────────────────────────────────────────────────────────

local q = C.shellQuote
local EMPTY = { exitCode = -1, stdout = "", stderr = "", timedOut = false }

local function run(cmd, cb, timeoutMs)
  noctalia.runAsync(cmd, function(result)
    if cb then cb(result or EMPTY) end
  end, timeoutMs or 10000)
end

local function after(ms, fn)
  if ms <= 0 then fn() return end
  run({ "sleep", string.format("%.3f", ms / 1000) }, function() fn() end, ms + 5000)
end

-- Calls `done` once every one of `n` branches has reported.
local function join(n, done)
  return function()
    n -= 1
    if n == 0 then done() end
  end
end

local function mpvCmd(args, cb)
  local payload = noctalia.json.encode({ command = args }) or "{}"
  run("printf '%s\\n' " .. q(payload) .. " | socat -t 1 - UNIX-CONNECT:" .. q(SOCK) .. " 2>/dev/null",
    function(result) if cb then cb(result) end end, 4000)
end

-- ── Noctalia's transition length ─────────────────────────────────────────────
-- The instant swap shortens it to 100 ms for a moment. The real value is kept in
-- PENDING_FILE meanwhile, so a crash mid-swap can be repaired on the next boot.

local function configuredTransitionMs()
  local pending = noctalia.readFile(PENDING_FILE)
  local fromPending = tonumber(pending)
  if fromPending then return fromPending end
  local v = tonumber(noctalia.getSetting("wallpaper.transition_duration"))
  if not v or v < 0 then v = 1500 end
  return math.floor(v)
end

local function setTransitionMs(ms, cb)
  run({ "noctalia", "msg", "config-set", "wallpaper.transition_duration", tostring(math.floor(ms)) },
    function() if cb then cb() end end, 5000)
end

local function restoreTransition(cb)
  local pending = tonumber((noctalia.readFile(PENDING_FILE)))
  if not pending then if cb then cb() end return end
  setTransitionMs(pending, function()
    noctalia.removeFile(PENDING_FILE)
    if cb then cb() end
  end)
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
  local opts = { "loop-file=inf", "panscan=1.0", "keep-open=yes", "pause=yes", "input-ipc-server=" .. SOCK }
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
local READY_DEADLINE_MS = 6000

local function mpvGet(prop, cb)
  mpvCmd({ "get_property", prop }, function(r)
    local reply = noctalia.json.decode((r.stdout or ""):match("[^\n]+") or "")
    cb(type(reply) == "table" and reply.error == "success" and reply.data or nil)
  end)
end

local function startVideo(src, cb)
  local t0 = noctalia.nowMs()
  noctalia.mkdirAll(C.RUN)
  noctalia.runAsync("exec setsid -f mpvpaper " .. mpvpaperFlags() .. "-o " .. q(mpvOptions()) ..
    " '*' " .. q(src) .. " >/dev/null 2>&1")

  local function play()
    if noctalia.getConfig("stacking") == "hide" then
      for _, o in ipairs(noctalia.outputs()) do noctalia.setWallpaperEnabled(o.name, false) end
    end
    mpvCmd({ "set_property", "pause", false }, function()
      debug("video on screen after " .. ms(t0) .. " ms")
      cb(true)
    end)
  end

  local function poll()
    mpvGet("vo-configured", function(ready)
      if ready == true then play() return end
      if noctalia.nowMs() - t0 < READY_DEADLINE_MS then
        after(25, poll)
        return
      end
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
    end)
  end
  after(150, poll)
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

-- Freeze the running video and give Noctalia (underneath) its exact frame.
-- Nothing changes on screen; the frozen video stays on top until killVideo.
-- cb(framePath | nil)
local function freezeAndSwap(cb)
  videoRunning(function(running)
    if not running then cb(nil) return end
    noctalia.mkdirAll(C.STILLS)
    local frame = C.STILLS .. "/frame-" .. tostring(noctalia.nowMs()) .. ".jpg"
    local original = configuredTransitionMs()
    noctalia.writeFile(PENDING_FILE, tostring(original))

    local tf = noctalia.nowMs()
    local ready = join(2, function()
      debug("freeze: captured+shortened in " .. ms(tf) .. " ms")
      if not noctalia.fileExists(frame) then
        restoreTransition(function() cb(nil) end)
        return
      end
      noctalia.setWallpaper(frame)
      after(130, function()
        debug("freeze: slept, " .. ms(tf) .. " ms")
        restoreTransition(function()
          debug("freeze: restored duration, " .. ms(tf) .. " ms")
          cleanupStills(frame)
          cb(frame)
        end)
      end)
    end)

    mpvCmd({ "set_property", "pause", true }, function()
      mpvCmd({ "screenshot-to-file", frame, "video" }, ready)
    end)
    setTransitionMs(100, ready)
  end)
end

-- Warm the page cache so a cold file does not stall mpv's first frame.
local function prefetch(src)
  noctalia.runAsync("head -c 100000000 " .. q(src) .. " >/dev/null 2>&1")
end

-- How long before Noctalia's animation ends to launch mpvpaper (~0.3 s to map).
local function launchLeadMs()
  local v = tonumber(noctalia.getConfig("launch_lead_ms"))
  return v or 300
end

-- ── Actions (each calls done() exactly once) ─────────────────────────────────

local function applyLive(src, done)
  if not available then
    noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.missing", { deps = table.concat(missing, ", ") }))
    done()
    return
  end
  if not noctalia.fileExists(src) then
    noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.not_found", { file = C.basename(src) }))
    done()
    return
  end
  local t0 = noctalia.nowMs()
  prefetch(src)
  freezeAndSwap(function(_frame)
    ensurePoster(src, function(poster)
      local transition = configuredTransitionMs()
      if poster then noctalia.setWallpaper(poster) end
      debug("transition started after " .. ms(t0) .. " ms")
      killVideo(function()
        st.mode = "live"
        st.video = src
        persist()
        publish()
        local wait = poster and math.max(0, transition - launchLeadMs()) or 0
        after(wait, function()
          startVideo(src, function(ok)
            if not ok then
              st.mode = "still"
              st.image = poster or st.image
              persist()
            end
            debug("live switch done in " .. ms(t0) .. " ms")
            done()
          end)
        end)
      end)
    end)
  end)
end

local function applyImage(src, done)
  if not noctalia.fileExists(src) then
    noctalia.notifyError(noctalia.tr("notify.title"), noctalia.tr("notify.not_found", { file = C.basename(src) }))
    done()
    return
  end
  freezeAndSwap(function(_frame)
    noctalia.setWallpaper(src)
    killVideo(function()
      st.mode = "still"
      st.image = src
      persist()
      done()
    end)
  end)
end

-- Freeze on the exact frame showing and hand it to Noctalia.
local function freeze(done)
  freezeAndSwap(function(frame)
    killVideo(function()
      st.mode = "still"
      if frame then
        st.image = frame
      elseif st.video then
        st.image = C.posterPath(st.video)
      end
      persist()
      done()
    end)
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
  if st.mode ~= "live" or not st.video then done() return end
  if not available then done() return end
  if not noctalia.fileExists(st.video) then
    st.mode = "still"
    persist()
    noctalia.notify(noctalia.tr("notify.title"), noctalia.tr("notify.not_found", { file = C.basename(st.video) }))
    done()
    return
  end
  local src = st.video
  -- Plugin reload/update: the video kept running; adopt it instead of restarting.
  mpvCmd({ "get_property", "path" }, function(r)
    local reply = noctalia.json.decode((r.stdout or ""):match("[^\n]+") or "")
    if type(reply) == "table" and reply.data == src then
      debug("adopted the running video")
      mpvCmd({ "set_property", "pause", false }, function() done() end)
      return
    end
    killVideo(function()
      ensurePoster(src, function(poster)
        local current = nil
        local outputs = noctalia.outputs()
        if outputs[1] then current = noctalia.wallpaperPath(outputs[1].name) end
        if poster and current ~= poster then noctalia.setWallpaper(poster) end
        after(math.max(0, configuredTransitionMs() - launchLeadMs() + 200), function()
          startVideo(src, function(_ok) done() end)
        end)
      end)
    end)
  end)
end

-- ── Job queue: one change at a time; a newer request replaces a waiting one ──

local ACTIONS = {
  set = function(job, done)
    local path = job.path and noctalia.expandPath(job.path) or ""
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
  jobStartedAt = noctalia.nowMs()
  local token = jobStartedAt
  publish()
  action(job, function()
    if busy and jobStartedAt == token then finishJob() end
  end)
end

local function enqueue(action, path)
  local job = { action = action, path = path }
  if busy then
    queued = job
  else
    startJob(job)
  end
end

-- Watchdog: never stay "busy" forever if a callback got lost.
function update()
  if busy and noctalia.nowMs() - jobStartedAt > JOB_TIMEOUT_MS then
    noctalia.log("lvwall: job timed out, recovering")
    restoreTransition()
    finishJob()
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
  publish()
  -- Only playback options need a relaunch (not e.g. the picker folders).
  local sig = playbackSignature()
  if sig == lastPlayback then return end
  lastPlayback = sig
  if st.mode == "live" and st.video then enqueue("set", st.video) end
end

function onExit(_signal, reason)
  if reason == "reload" then return end
  -- Leave Noctalia's own still (the video's first frame) and the user's
  -- transition length behind; detached so it survives our teardown.
  local pending = tonumber((noctalia.readFile(PENDING_FILE)))
  if pending then
    noctalia.runAsync({ "noctalia", "msg", "config-set", "wallpaper.transition_duration", tostring(pending) })
    noctalia.removeFile(PENDING_FILE)
  end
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
-- Repair a swap interrupted by a crash, then bring the live wallpaper back.
restoreTransition(function()
  enqueue("restore", nil)
end)
