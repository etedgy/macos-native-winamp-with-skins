"use strict";
// Spotify control plane.
//
// Audio is played by a native librespot child process (a real Spotify Connect
// device) — see Sources/Librespot.swift. This module finds that device, makes
// it the active one, and drives transport + reads now-playing through the
// Spotify Connect Web API. The native shell owns OAuth and token refresh.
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

  // ---- Now-playing poll ----
  var lastState = { title: "", artist: "", paused: true, positionMs: 0, durationMs: 0 };
  function publishNowPlaying() {
    report({ title: lastState.title, artist: lastState.artist, paused: lastState.paused });
  }
  function poll() {
    if (!Control.active) return;
    api("GET", "me/player/currently-playing").then(function (r) {
      return r.status === 200 ? r.json() : null;
    }).then(function (s) {
      if (s && s.item) {
        lastState.title = s.item.name || "";
        lastState.artist = (s.item.artists || []).map(function (a) { return a.name; }).join(", ");
        lastState.paused = !s.is_playing;
        lastState.positionMs = s.progress_ms || 0;
        lastState.durationMs = s.item.duration_ms || 0;
        publishNowPlaying();
      }
    }).catch(function () {});
  }
  setInterval(poll, 3000);

  // ---- Transport (Spotify Connect Web API) ----
  function clamp(n, lo, hi) { return Math.max(lo, Math.min(hi, n)); }

  var Control = {
    active: false,
    play: function (body) {
      api("PUT", "me/player/play" + (deviceId ? "?device_id=" + encodeURIComponent(deviceId) : ""), body || undefined)
        .catch(function () {});
    },
    pause: function () { api("PUT", "me/player/pause").catch(function () {}); },
    togglePlay: function () {
      api("GET", "me/player").then(function (r) { return r.status === 200 ? r.json() : null; })
        .then(function (s) {
          if (s && s.is_playing) { Control.pause(); } else { Control.play(); }
        }).catch(function () { Control.play(); });
    },
    next: function () { api("POST", "me/player/next" + dev("")).catch(function () {}); },
    prev: function () { api("POST", "me/player/previous" + dev("")).catch(function () {}); },
    stop: function () { Control.pause(); },
    seekRelative: function (deltaSec) {
      var target = clamp(lastState.positionMs + deltaSec * 1000, 0,
                         lastState.durationMs || (lastState.positionMs + deltaSec * 1000));
      api("PUT", "me/player/seek?position_ms=" + Math.round(target)).catch(function () {});
      lastState.positionMs = target;
    },
    volumeDelta: function (deltaPct) {
      api("GET", "me/player").then(function (r) { return r.status === 200 ? r.json() : null; })
        .then(function (s) {
          var cur = (s && s.device && typeof s.device.volume_percent === "number") ? s.device.volume_percent : 50;
          api("PUT", "me/player/volume?volume_percent=" + Math.round(clamp(cur + deltaPct, 0, 100)))
            .catch(function () {});
        }).catch(function () {});
    },
    // Play a specific track/album/playlist on our engine.
    playUris: function (uris) { Control.play({ uris: uris }); },
    playContext: function (contextUri) { Control.play({ context_uri: contextUri }); },
  };
  window.SpotifyControl = Control;

  // ---- Native hooks ----
  window.nativeSpotifyConnect = function (token, name) {
    lastToken = token || null;
    if (name) deviceName = name;
    deviceId = null;
    Control.active = true;
    window.__spotifyActive = true;
    try { if (window.webamp) window.webamp.pause(); } catch (e) {}   // avoid double audio
    report({ status: "Connecting…" });
    findDevice(12);   // librespot needs a moment to register
    poll();
  };
  window.nativeSpotifyDisconnect = function () {
    Control.active = false;
    window.__spotifyActive = false;
    deviceId = null;
    lastState = { title: "", artist: "", paused: true, positionMs: 0, durationMs: 0 };
  };
})();
