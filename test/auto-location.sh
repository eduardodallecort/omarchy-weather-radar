#!/usr/bin/env bash
#
# What the radar works from when no location is stored.
#
# The stock weather widget then reports for wherever geo.omarchy.org places
# this network, and the radar follows it there until a location is stored,
# which wins. The unit tests cover the pure half — which of the two places is
# used, and how long until the lookup is made again — and pass whatever the
# shell does with those answers. What would go unnoticed without this is the
# wiring: the timer that asks, what it waits for and what stops it, which only
# the real `Service.qml` under Quickshell can show.
#
# The claims are about requests, so they are counted: the fake `curl` writes a
# line for every lookup, and can be switched to fail. Four runs:
#
#  1. Nothing stored, alerts on. The network's place is the location and the
#     alert is about it; a place found moments ago is not looked up again; a
#     failure keeps the place found; opening the map during an outage tries
#     again without using up the timer's quick retries; a location stored from
#     a terminal, with nobody calling reloadLocation(), is still found, wins,
#     is told about, and stops the lookups; clearing it asks again; and a
#     stored name with no coordinates is not replaced by the network's place,
#     and stops the lookups too.
#  2. Nothing stored, alerts off. Nothing is asked until the map opens, which
#     asks at once, and opening it again a moment later asks nothing more.
#  3. A location stored before the service starts. Nothing is asked.
#  4. No HOME at all. There is no location, and nothing is asked either.
#
# Offline by construction: `curl`, `omarchy-weather-location` and
# `omarchy-notification-send` are replaced on PATH. Needs `qs`; skips without
# it, and RADAR_REQUIRE_QS turns the skip into a failure, which is what CI
# sets.

source "$(dirname "$0")/harness.sh"
require qs

# ------------------------------------------------------------ the fake world

# The real omarchy-weather-location, reduced to what this exercises: a city, a
# bare name, and clearing.
fake omarchy-weather-location <<'FAKE'
#!/usr/bin/env bash
file=$HOME/.local/state/omarchy/settings/weather.json
case "$1" in
  --set)
    mkdir -p "$(dirname "$file")"
    if [[ -n ${3:-} ]]; then
      printf '{"name":"%s","latitude":%s,"longitude":%s}\n' "$2" "${3%,*}" "${3#*,}" > "$file"
    else
      printf '{"name":"%s"}\n' "$2" > "$file"
    fi
    ;;
  --clear) rm -f "$file" ;;
esac
FAKE

fake omarchy-notification-send <<FAKE
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$work/plugin/notifications.log"
FAKE

# Every lookup is a line in `lookups.log`, beside the probe rather than in a
# home, since one run has none. It answers as the real one does, or with no
# network at all when `mode` says "down" (Kit.setMode). The forecast is wet
# enough to alert, so that the alert half has something to say.
fake curl <<FAKE
#!/usr/bin/env bash
url=""
for arg in "\$@"; do case "\$arg" in https://*) url=\$arg ;; esac; done
case "\$url" in
  https://geo.omarchy.org/)
    echo lookup >> "$work/plugin/lookups.log"
    [[ \$(cat "$work/plugin/mode") == down ]] && exit 7
    echo '{"name":"Reykjavik","latitude":64.1466,"longitude":-21.9426,"country":"IS","timezone":"Atlantic/Reykjavik"}'
    ;;
  *api.open-meteo.com/v1/forecast*)
    cat <<'JSON'
[{"latitude":64.15,"longitude":-21.94,"timezone":"Atlantic/Reykjavik",
  "minutely_15":{"time":["2026-08-30T10:00","2026-08-30T10:15","2026-08-30T10:30","2026-08-30T10:45"],
                 "precipitation":[3.0,4.0,4.0,4.0],"precipitation_probability":[90,90,90,90]},
  "hourly":{"time":["2026-08-30T10:00"],"cape":[300.0],"wind_gusts_10m":[20.0]}}]
JSON
    ;;
  *) exit 22 ;;
esac
FAKE

stage_service

# ------------------------------------------------ 1. nothing stored, alerts on

cat > "$work/plugin/probe.qml" <<'PROBE'
import QtQuick
import Quickshell

ShellRoot {
  id: harness

  property var s: serviceLoader.item
  property int phase: 0
  property real phaseStarted: 0

  Kit { id: kit; service: harness.s }

  Loader {
    id: serviceLoader
    source: Qt.resolvedUrl("Service.qml")
    onStatusChanged: {
      if (status === Loader.Error) { kit.report("loaded", "error"); Qt.quit() }
      if (status === Loader.Ready && item) {
        item.settings = {
          alertsEnabled: true, alertRadiusKm: 100, alertMinIntensity: "Light",
          colorScheme: "TITAN", defaultZoom: 7, smoothTiles: true,
          showSnow: true, showLabel: false
        }
        kit.report("loaded", "yes")
        harness.next()
      }
    }
  }

  function next() { phase++; phaseStarted = Date.now() }
  function countLookups() { kit.shell("cat '" + kit.path("lookups.log") + "' | wc -l") }
  function toasts(place) { kit.shell("cat '" + kit.path("notifications.log") + "' 2> /dev/null | grep -c " + place) }
  // The map opened and closed again, the one way a lookup is made outside the
  // timer.
  function glance() { s.acquireManifest(); s.releaseManifest() }
  // As the panel does it: the command, then reloadLocation().
  function store(args) {
    kit.shell("omarchy-weather-location " + args)
    pendingReload = true
  }
  property bool pendingReload: false

  Timer {
    interval: 20
    repeat: true
    running: true
    onTriggered: {
      if (!s || !kit.shellDone) return
      if (pendingReload) {
        pendingReload = false
        s.reloadLocation()
        harness.phaseStarted = Date.now()
        return
      }
      var waited = Date.now() - harness.phaseStarted

      if (phase === 1) {
        if (s.locationState !== "ready" && waited < 5000) return
        kit.report("found.state", s.locationState)
        kit.report("found.name", s.locationName)
        kit.report("found.stored", s.locationStored)
        countLookups()
        next()
      } else if (phase === 2) {
        kit.report("found.lookups", kit.shellAnswer)
        next()
      } else if (phase === 3) {
        if (s.notifiedLevel === 0 && waited < 10000) return
        toasts("Reykjavik")
        next()
      } else if (phase === 4) {
        // The toast is sent by a process of its own, so it lands a moment
        // after the level is raised.
        if (kit.shellAnswer === "0" && waited < 3000) { toasts("Reykjavik"); return }
        kit.report("alert.named", kit.shellAnswer)
        // Moments after it answered, as opening the map would ask.
        s.detectLocation()
        next()
      } else if (phase === 5) {
        if (waited < 500) return
        countLookups()
        next()
      } else if (phase === 6) {
        kit.report("again.lookups", kit.shellAnswer)
        kit.setMode("down")
        next()
      } else if (phase === 7) {
        // A minute on, as far as the floor is concerned, the network gone, and
        // the timer asking.
        s.lastDetectCheckMs = 0
        s.detectLocation(true)
        next()
      } else if (phase === 8) {
        if (s.detectFailures === 0 && waited < 5000) return
        kit.report("failed.failures", s.detectFailures)
        kit.report("failed.name", s.locationName)
        // Someone opening the map to see why: after a failure that asks at
        // once, and its failure is not the timer's to count.
        glance()
        next()
      } else if (phase === 9) {
        if (waited < 500) return
        kit.report("outage.failures", s.detectFailures)
        countLookups()
        next()
      } else if (phase === 10) {
        kit.report("outage.lookups", kit.shellAnswer)
        kit.setMode("ok")
        next()
      } else if (phase === 11) {
        // Stored from a terminal, with nobody calling reloadLocation(), on a
        // machine where the settings directory did not exist to be watched.
        // Only the location retry can find it.
        kit.shell("omarchy-weather-location --set Marmeleiro -26.1478,-53.0272")
        next()
      } else if (phase === 12) {
        if (!s.locationStored && waited < 8000) return
        kit.report("stored.name", s.locationName)
        kit.report("stored.stored", s.locationStored)
        // The last lookup failed, so the floor would let one through here:
        // only the gate holds it back.
        glance()
        next()
      } else if (phase === 13) {
        if (waited < 500) return
        countLookups()
        next()
      } else if (phase === 14) {
        kit.report("stored.lookups", kit.shellAnswer)
        toasts("Marmeleiro")
        next()
      } else if (phase === 15) {
        // Somewhere new, under the same weather as the network's place, which
        // was already told about.
        if (kit.shellAnswer === "0" && waited < 5000) { toasts("Marmeleiro"); return }
        kit.report("stored.named", kit.shellAnswer)
        store("--clear")
        next()
      } else if (phase === 16) {
        if (waited < 1000) return
        kit.report("cleared.name", s.locationName)
        countLookups()
        next()
      } else if (phase === 17) {
        kit.report("cleared.lookups", kit.shellAnswer)
        store("--set Comsbao")
        next()
      } else if (phase === 18) {
        if (waited < 300) return
        kit.report("named.state", s.locationState)
        kit.report("named.name", s.locationName)
        // Past the floor again, so that only the gate holds a lookup back.
        s.lastDetectCheckMs = 0
        glance()
        next()
      } else if (phase === 19) {
        if (waited < 500) return
        countLookups()
        next()
      } else if (phase === 20) {
        kit.report("named.lookups", kit.shellAnswer)
        kit.report("done", "yes")
        Qt.quit()
      }
    }
  }
}
PROBE

: > "$work/plugin/lookups.log"
echo ok > "$work/plugin/mode"
run_qs 60 HOME="$home"
require_done

echo "nothing stored, alerts on"
check "the network's place is a location"                  "ready"      "$(value found.state)"
check "named as the lookup names it"                       "Reykjavik"  "$(value found.name)"
check "and known not to be stored"                         "false"      "$(value found.stored)"
check "one lookup"                                         "1"          "$(value found.lookups)"
check "the alert follows the network's place"              "1"          "$(value alert.named)"
check "a place found moments ago is not looked up again"   "1"          "$(value again.lookups)"
check "a timed lookup that fails is counted"               "1"          "$(value failed.failures)"
check "and keeps the place found before it"                "Reykjavik"  "$(value failed.name)"
check "opening the map in an outage tries again"           "3"          "$(value outage.lookups)"
check "without using up the timer's quick retries"         "1"          "$(value outage.failures)"
check "a location stored from a terminal is found"         "Marmeleiro" "$(value stored.name)"
check "and is known as stored"                             "true"       "$(value stored.stored)"
check "and told about, a move from the network's place"    "1"          "$(value stored.named)"
check "once a location is stored the lookups stop"         "3"          "$(value stored.lookups)"
check "clearing it returns to the network's place"         "Reykjavik"  "$(value cleared.name)"
check "and asks again"                                     "4"          "$(value cleared.lookups)"
check "a name with no coordinates is not replaced"         "unresolved" "$(value named.state)"
check "by the network's place"                             "Comsbao"    "$(value named.name)"
check "and stops the lookups as well"                      "4"          "$(value named.lookups)"

# ------------------------------------------------ 2 to 4: when nothing is asked

# Settles, opens the map, then closes it and opens it again, with alerts on or
# off as ALERTS says.
cat > "$work/plugin/probe.qml" <<'PROBE'
import QtQuick
import Quickshell

ShellRoot {
  id: harness

  property var s: serviceLoader.item
  property int phase: 0
  property real phaseStarted: 0

  Kit { id: kit; service: harness.s }

  Loader {
    id: serviceLoader
    source: Qt.resolvedUrl("Service.qml")
    onStatusChanged: {
      if (status === Loader.Error) { kit.report("loaded", "error"); Qt.quit() }
      if (status === Loader.Ready && item) {
        item.settings = {
          alertsEnabled: Quickshell.env("ALERTS") === "on", alertRadiusKm: 100,
          alertMinIntensity: "Light", colorScheme: "TITAN", defaultZoom: 7
        }
        kit.report("loaded", "yes")
        harness.next()
      }
    }
  }

  function next() { phase++; phaseStarted = Date.now() }
  function countLookups() { kit.shell("cat '" + kit.path("lookups.log") + "' | wc -l") }

  Timer {
    interval: 20
    repeat: true
    running: true
    onTriggered: {
      if (!s || !kit.shellDone) return
      var waited = Date.now() - harness.phaseStarted

      if (phase === 1) {
        if (waited < 2500) return
        countLookups()
        next()
      } else if (phase === 2) {
        kit.report("start.lookups", kit.shellAnswer)
        s.acquireManifest()
        next()
      } else if (phase === 3) {
        if (waited < 1500) return
        kit.report("opened.state", s.locationState)
        kit.report("opened.name", s.locationName)
        countLookups()
        next()
      } else if (phase === 4) {
        kit.report("opened.lookups", kit.shellAnswer)
        kit.reopen()
        next()
      } else if (phase === 5) {
        if (waited < 1000) return
        countLookups()
        next()
      } else if (phase === 6) {
        kit.report("reopened.lookups", kit.shellAnswer)
        kit.report("done", "yes")
        Qt.quit()
      }
    }
  }
}
PROBE

run() { # label, then env arguments
  local label=$1; shift
  : > "$work/plugin/lookups.log"
  run_qs 30 "$@"
  printf '%s\n' "$out" > "$work/$label.out"
  require_done
}

mkdir -p "$work/home-off"
run alerts-off HOME="$work/home-off" ALERTS=off

echo
echo "nothing stored, alerts off"
check "with the map closed nothing is asked"               "0"          "$(value start.lookups)"
check "opening the map asks at once"                       "1"          "$(value opened.lookups)"
check "and works from the answer"                          "Reykjavik"  "$(value opened.name)"
check "opening it again a moment later asks nothing more"  "1"          "$(value reopened.lookups)"

mkdir -p "$work/home-stored/.local/state/omarchy/settings"
printf '{"name":"Marmeleiro","latitude":-26.1478,"longitude":-53.0272}\n' \
  > "$work/home-stored/.local/state/omarchy/settings/weather.json"
run stored HOME="$work/home-stored" ALERTS=on

echo
echo "a location stored before the start"
check "the stored location is the one used"                "Marmeleiro" "$(value opened.name)"
check "a machine that starts with a location stored does not ask where it is" "0" \
  "$(( $(value start.lookups) + $(value opened.lookups) + $(value reopened.lookups) ))"

run nohome -u HOME ALERTS=on

echo
echo "no HOME"
check "there is no location"                               "unset"      "$(value opened.state)"
check "and nothing is asked"                               "0" \
  "$(( $(value start.lookups) + $(value opened.lookups) + $(value reopened.lookups) ))"

finish "auto location"
