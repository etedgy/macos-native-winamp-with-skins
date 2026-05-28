"use strict";
// Spotify control plane.
//
// Audio is played by a native librespot child process (a real Spotify Connect
// device) — see Sources/Librespot.swift. This module finds that device, makes
// it the active one, drives transport + reads now-playing through the Spotify
// Connect Web API, and re-routes the Winamp skin (Webamp) UI so its buttons,
// sliders, time display and marquee operate on Spotify when connected.
(function () {
  function post(name, payload) {
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[name]) {
      window.webkit.messageHandlers[name].postMessage(payload);
    }
  }
  function report(obj) { post("spotifyState", obj); }

  // ---- Token bridge (native owns refresh) ----
  var pendingTokenResolvers = [];
  var lastToken = null;
  function requestToken() {
    return new Promise(function (resolve) {
      pendingTokenResolvers.push(resolve);
      post("spotifyToken", 1);
    });
  }
  window.__spotifyDeliverToken = function (token) {
    lastToken = token || null;
    var rs = pendingTokenResolvers; pendingTokenResolvers = [];
    rs.forEach(function (r) { r(lastToken); });
  };

  // ---- Web API helper ----
  function api(method, path, body) {
    return requestToken().then(function (token) {
      if (!token) return Promise.reject(new Error("not authenticated"));
      var opts = { method: method, headers: { Authorization: "Bearer " + token } };
      if (body !== undefined) {
        opts.headers["Content-Type"] = "application/json";
        opts.body = JSON.stringify(body);
      }
      return fetch("https://api.spotify.com/v1/" + path, opts);
    });
  }

  // ---- Device discovery / transfer ----
  var deviceName = "Winamp (macOS)";
  var deviceId = null;

  function findDevice(attemptsLeft) {
    if (!Control.active) return;
    api("GET", "me/player/devices").then(function (r) {
      return r.status === 200 ? r.json() : null;
    }).then(function (d) {
      var dev = d && d.devices && d.devices.filter(function (x) { return x.name === deviceName; })[0];
      if (dev) {
        deviceId = dev.id;
        report({ status: "Spotify engine ready" });
        // Make our engine the active device (don't auto-start playback).
        api("PUT", "me/player", { device_ids: [deviceId], play: false }).catch(function () {});
      } else if (attemptsLeft > 0) {
        setTimeout(function () { findDevice(attemptsLeft - 1); }, 1500);
      } else {
        report({ status: "Waiting for Spotify engine…" });
      }
    }).catch(function () {
      if (attemptsLeft > 0) setTimeout(function () { findDevice(attemptsLeft - 1); }, 1500);
    });
  }

  // Append ?device_id= so commands target our engine even if it isn't active yet.
  function dev(qs) {
    if (!deviceId) return qs || "";
    var sep = qs ? "&" : "?";
    return (qs || "") + sep + "device_id=" + encodeURIComponent(deviceId);
  }

  // ---- Now-playing state + Webamp reflection ----
  var lastState = { title: "", artist: "", paused: true, positionMs: 0, durationMs: 0, trackId: null };
  var localTickTimer = null;
  var lastPollAt = 0;

  function clamp(n, lo, hi) { return Math.max(lo, Math.min(hi, n)); }

  // Suppression flag — set true while we dispatch synthetic actions into Webamp
  // so the store wrapper doesn't loop them back out to the Spotify API.
  var reflecting = false;
  function reflect(fn) { reflecting = true; try { fn(); } finally { reflecting = false; } }

  // Dispatch into Webamp without going through our wrapper.
  function rawDispatch(action) {
    if (!window.webamp || !window.webamp.store) return;
    reflect(function () { window.webamp.store.dispatch(action); });
  }

  // Push current title/artist/duration/position into the Webamp UI so the skin
  // marquee and time display reflect what's playing on Spotify.
  function reflectMediaToSkin() {
    if (!window.webamp || !window.webamp.store) return;
    var lengthSec = Math.round((lastState.durationMs || 0) / 1000);
    var posSec = Math.round((lastState.positionMs || 0) / 1000);
    var title = lastState.artist
      ? lastState.artist + " – " + lastState.title
      : (lastState.title || "");
    // Webamp uses SET_MEDIA for length/kbps/khz/channels and UPDATE_TIME_ELAPSED
    // for the running clock; SET_MEDIA_TAGS provides the marquee text.
    rawDispatch({ type: "SET_MEDIA", length: lengthSec || 0, kbps: "320", khz: "44", channels: 2 });
    rawDispatch({ type: "SET_MEDIA_DURATION", duration: lengthSec || 0 });
    rawDispatch({ type: "SET_MEDIA_TAGS", title: title, sampleRate: 44100, bitrate: 320000, numberOfChannels: 2,
                  artist: lastState.artist || "", album: "", albumArtUrl: null });
    rawDispatch({ type: "UPDATE_TIME_ELAPSED", elapsed: posSec });
    rawDispatch({ type: lastState.paused ? "PAUSE" : "PLAY" });
  }

  // Drive the elapsed-time counter locally between polls so the skin's clock
  // doesn't stutter every 3 seconds.
  function startLocalTick() {
    if (localTickTimer) return;
    localTickTimer = setInterval(function () {
      if (!Control.active) return;
      if (!lastState.paused && lastState.durationMs > 0) {
        var dt = Date.now() - lastPollAt;
        var pos = clamp(lastState.positionMs + dt, 0, lastState.durationMs);
        rawDispatch({ type: "UPDATE_TIME_ELAPSED", elapsed: Math.round(pos / 1000) });
      }
    }, 500);
  }
  function stopLocalTick() {
    if (localTickTimer) { clearInterval(localTickTimer); localTickTimer = null; }
  }

  function publishNowPlaying() {
    report({ title: lastState.title, artist: lastState.artist, paused: lastState.paused });
  }

  // ---- Spotify queue → Webamp playlist ----
  //
  // We poll /me/player/queue and reflect the current track + upcoming items
  // into Webamp's playlist UI as a passive display (transport stays driven by
  // Spotify; the playlist is purely visual). Each track points at a tiny silent
  // placeholder blob so Webamp can register the URL without producing audio.
  var silentUrl = null;
  function silentBlobUrl() {
    if (silentUrl) return silentUrl;
    var bytes = new Uint8Array([
      0x52,0x49,0x46,0x46,0x24,0x00,0x00,0x00,0x57,0x41,0x56,0x45,0x66,0x6d,0x74,0x20,
      0x10,0x00,0x00,0x00,0x01,0x00,0x01,0x00,0x44,0xac,0x00,0x00,0x88,0x58,0x01,0x00,
      0x02,0x00,0x10,0x00,0x64,0x61,0x74,0x61,0x00,0x00,0x00,0x00,
    ]);
    silentUrl = URL.createObjectURL(new Blob([bytes], { type: "audio/wav" }));
    return silentUrl;
  }

  var lastQueueIds = "";
  var queuePollTimer = null;
  function pollQueue() {
    if (!Control.active || !window.webamp) return;
    api("GET", "me/player/queue").then(function (r) {
      return r.status === 200 ? r.json() : null;
    }).then(function (q) {
      if (!q) return;
      var items = [];
      if (q.currently_playing) items.push(q.currently_playing);
      (q.queue || []).slice(0, 24).forEach(function (t) { items.push(t); });
      var ids = items.map(function (t) { return t && t.id; }).join("|");
      if (ids === lastQueueIds) return;
      lastQueueIds = ids;
      var blobUrl = silentBlobUrl();
      var tracks = items.filter(function (t) { return t && t.id; }).map(function (t) {
        var artist = (t.artists || []).map(function (a) { return a.name; }).join(", ");
        return {
          url: blobUrl,
          duration: (t.duration_ms || 0) / 1000,
          metaData: { title: t.name || "", artist: artist, album: (t.album && t.album.name) || "" },
        };
      });
      reflect(function () {
        try { window.webamp.store.dispatch({ type: "REMOVE_ALL_TRACKS" }); } catch (e) {}
        try { window.webamp.appendTracks(tracks); } catch (e) {}
      });
    }).catch(function () {});
  }

  function poll() {
    if (!Control.active) return;
    api("GET", "me/player/currently-playing").then(function (r) {
      return r.status === 200 ? r.json() : null;
    }).then(function (s) {
      if (s && s.item) {
        var prevId = lastState.trackId;
        lastState.title = s.item.name || "";
        lastState.artist = (s.item.artists || []).map(function (a) { return a.name; }).join(", ");
        lastState.paused = !s.is_playing;
        lastState.positionMs = s.progress_ms || 0;
        lastState.durationMs = s.item.duration_ms || 0;
        lastState.trackId = s.item.id || null;
        lastPollAt = Date.now();
        publishNowPlaying();
        reflectMediaToSkin();
        void prevId;
      }
    }).catch(function () {});
  }
  setInterval(poll, 3000);

  function startQueuePoll() {
    if (queuePollTimer) return;
    pollQueue();
    queuePollTimer = setInterval(pollQueue, 5000);
  }
  function stopQueuePoll() {
    if (queuePollTimer) { clearInterval(queuePollTimer); queuePollTimer = null; }
    lastQueueIds = "";
  }

  // ---- Transport (Spotify Connect Web API) ----

  var Control = {
    active: false,
    play: function (body) {
      api("PUT", "me/player/play" + (deviceId ? "?device_id=" + encodeURIComponent(deviceId) : ""), body || undefined)
        .catch(function () {});
      lastState.paused = false;
      rawDispatch({ type: "PLAY" });
    },
    pause: function () {
      api("PUT", "me/player/pause" + dev("")).catch(function () {});
      lastState.paused = true;
      rawDispatch({ type: "PAUSE" });
    },
    togglePlay: function () {
      if (lastState.paused) { Control.play(); } else { Control.pause(); }
    },
    next: function () { api("POST", "me/player/next" + dev("")).catch(function () {}); setTimeout(poll, 600); },
    prev: function () { api("POST", "me/player/previous" + dev("")).catch(function () {}); setTimeout(poll, 600); },
    stop: function () { Control.pause(); },
    seekRelative: function (deltaSec) {
      Control.seekToMs(clamp(lastState.positionMs + deltaSec * 1000, 0,
                              lastState.durationMs || (lastState.positionMs + deltaSec * 1000)));
    },
    seekToPercent: function (pct) {
      if (lastState.durationMs <= 0) return;
      Control.seekToMs(clamp(pct, 0, 100) / 100 * lastState.durationMs);
    },
    seekToMs: function (ms) {
      var target = Math.round(ms);
      api("PUT", "me/player/seek?position_ms=" + target + (deviceId ? "&device_id=" + encodeURIComponent(deviceId) : ""))
        .catch(function () {});
      lastState.positionMs = target;
      lastPollAt = Date.now();
      rawDispatch({ type: "UPDATE_TIME_ELAPSED", elapsed: Math.round(target / 1000) });
    },
    volumeDelta: function (deltaPct) {
      api("GET", "me/player").then(function (r) { return r.status === 200 ? r.json() : null; })
        .then(function (s) {
          var cur = (s && s.device && typeof s.device.volume_percent === "number") ? s.device.volume_percent : 50;
          Control.setVolumeAbs(cur + deltaPct);
        }).catch(function () {});
    },
    setVolumeAbs: (function () {
      // Debounce so dragging the Webamp slider doesn't spam the Web API.
      var pending = null, t = null;
      return function (pct) {
        pending = Math.round(clamp(pct, 0, 100));
        rawDispatch({ type: "SET_VOLUME", volume: pending });
        if (t) clearTimeout(t);
        t = setTimeout(function () {
          var v = pending; pending = null; t = null;
          api("PUT", "me/player/volume?volume_percent=" + v + (deviceId ? "&device_id=" + encodeURIComponent(deviceId) : ""))
            .catch(function () {});
        }, 150);
      };
    })(),
    // Play a specific track/album/playlist on our engine.
    playUris: function (uris) { Control.play({ uris: uris }); },
    playContext: function (contextUri) { Control.play({ context_uri: contextUri }); },
  };
  window.SpotifyControl = Control;

  // ---- Webamp store interception ----
  //
  // Skin button clicks (play/pause/stop/next/prev) and slider drags all dispatch
  // through window.webamp.store. We wrap dispatch so user-driven actions get
  // re-routed to Spotify when connected. Our own synthetic dispatches set the
  // `reflecting` flag and pass through untouched.
  var origDispatch = null;
  function installStoreWrapper() {
    if (!window.webamp || !window.webamp.store || origDispatch) return;
    var store = window.webamp.store;
    origDispatch = store.dispatch.bind(store);
    store.dispatch = function (action) {
      if (reflecting || !Control.active || !action || !action.type) return origDispatch(action);
      switch (action.type) {
        case "PLAY":
          // Resume Spotify; let the synthetic PLAY reach the store so UI flips.
          api("PUT", "me/player/play" + (deviceId ? "?device_id=" + encodeURIComponent(deviceId) : ""))
            .catch(function () {});
          lastState.paused = false;
          return origDispatch(action);
        case "PAUSE":
          api("PUT", "me/player/pause" + dev("")).catch(function () {});
          lastState.paused = true;
          return origDispatch(action);
        case "STOP":
          api("PUT", "me/player/pause" + dev("")).catch(function () {});
          lastState.paused = true;
          return origDispatch(action);
        case "SEEK_TO_PERCENT_COMPLETE":
          Control.seekToPercent(action.percent);
          return;
        case "SET_VOLUME":
          // Skin slider dragged — debounce to Spotify; let store update UI.
          Control.setVolumeAbs(action.volume);
          return;   // setVolumeAbs already dispatched a synthetic SET_VOLUME
        case "SET_BALANCE":
          // Spotify Connect has no balance — let it update Webamp UI only.
          return origDispatch(action);
        case "PLAY_TRACK":
          // Triggered by next/prev or playlist double-click — for Spotify we
          // can only translate the next/prev case; double-clicking a local
          // track when Spotify is active is ambiguous, so just no-op.
          return;
        default:
          return origDispatch(action);
      }
    };
  }
  function uninstallStoreWrapper() {
    if (!window.webamp || !window.webamp.store || !origDispatch) return;
    window.webamp.store.dispatch = origDispatch;
    origDispatch = null;
  }

  // ---- Skin transport buttons: DOM-level click intercept ----
  //
  // The transport-button clicks in the skin dispatch thunks that short-circuit
  // when the playlist is empty (or otherwise don't reduce to a plain {type:PLAY}
  // action our dispatch wrapper would catch). Intercepting clicks on the actual
  // DOM elements in the capture phase gives us a deterministic hook.
  var clickIntercept = null;
  function installClickIntercept() {
    if (clickIntercept) return;
    clickIntercept = function (e) {
      if (!Control.active) return;
      var t = e.target;
      if (!t || typeof t.closest !== "function") return;
      var btn = t.closest(".actions #play, .actions #pause, .actions #stop, .actions #next, .actions #previous");
      if (!btn) return;
      e.stopPropagation();
      e.preventDefault();
      switch (btn.id) {
        case "play":     Control.play(); break;
        case "pause":    Control.togglePlay(); break;
        case "stop":     Control.stop(); break;
        case "next":     Control.next(); break;
        case "previous": Control.prev(); break;
      }
    };
    document.addEventListener("mousedown", clickIntercept, true);
    document.addEventListener("click", clickIntercept, true);
  }
  function uninstallClickIntercept() {
    if (!clickIntercept) return;
    document.removeEventListener("mousedown", clickIntercept, true);
    document.removeEventListener("click", clickIntercept, true);
    clickIntercept = null;
  }

  // Wrap the public next/previous methods so the skin's next/prev buttons
  // (which go through the API path, not a single dispatch) drive Spotify too.
  var origNext = null, origPrev = null;
  function installApiWrapper() {
    if (!window.webamp || origNext) return;
    if (typeof window.webamp.nextTrack === "function") {
      origNext = window.webamp.nextTrack.bind(window.webamp);
      window.webamp.nextTrack = function () { if (Control.active) { Control.next(); } else { origNext(); } };
    }
    if (typeof window.webamp.previousTrack === "function") {
      origPrev = window.webamp.previousTrack.bind(window.webamp);
      window.webamp.previousTrack = function () { if (Control.active) { Control.prev(); } else { origPrev(); } };
    }
  }
  function uninstallApiWrapper() {
    if (!window.webamp) return;
    if (origNext) { window.webamp.nextTrack = origNext; origNext = null; }
    if (origPrev) { window.webamp.previousTrack = origPrev; origPrev = null; }
  }

  // Mute / unmute every Webamp <audio> element so reflected PLAY actions don't
  // produce local audio. We re-apply on a short interval because Webamp may
  // create/destroy the element as tracks change.
  var muteTimer = null;
  function applyMute(on) {
    document.querySelectorAll("audio").forEach(function (el) {
      el.muted = !!on;
      if (on) try { el.pause(); } catch (e) {}
    });
  }
  function startMuteWatch() {
    if (muteTimer) return;
    applyMute(true);
    muteTimer = setInterval(function () { applyMute(true); }, 1000);
  }
  function stopMuteWatch() {
    if (muteTimer) { clearInterval(muteTimer); muteTimer = null; }
    applyMute(false);
  }

  // ---- Native hooks ----
  window.nativeSpotifyConnect = function (token, name) {
    lastToken = token || null;
    if (name) deviceName = name;
    deviceId = null;
    Control.active = true;
    window.__spotifyActive = true;
    try { if (window.webamp) window.webamp.pause(); } catch (e) {}   // avoid double audio
    installStoreWrapper();
    installApiWrapper();
    installClickIntercept();
    startMuteWatch();
    startLocalTick();
    startQueuePoll();
    report({ status: "Connecting…" });
    findDevice(12);   // librespot needs a moment to register
    poll();
  };
  window.nativeSpotifyDisconnect = function () {
    Control.active = false;
    window.__spotifyActive = false;
    deviceId = null;
    lastState = { title: "", artist: "", paused: true, positionMs: 0, durationMs: 0, trackId: null };
    stopLocalTick();
    stopQueuePoll();
    stopMuteWatch();
    uninstallStoreWrapper();
    uninstallApiWrapper();
    uninstallClickIntercept();
  };
})();
