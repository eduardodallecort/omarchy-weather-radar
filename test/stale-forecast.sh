#!/usr/bin/env bash
#
# What a forecast response is an answer to.
#
# A check takes as long as curl takes — up to twelve seconds — and both halves
# of the question it asks can move while it is out. The user picks a different
# city, or widens the alert radius, and the handlers that react to that call
# checkNow(), which refuses to start a second request while one is in flight.
# So the change is left with nothing running for it, and the response that
# eventually lands answers the question nobody is asking any more.
#
# Unchecked, the visible result is a notification built from one city's forecast
# and another city's name: the body ends with `locationName`, read at the moment
# the toast is built rather than at the moment the request went out.
#
# This runs the real Service.qml under Quickshell with a curl that takes two
# seconds to answer and reports a different severity per city, changes the
# location while the first request is in flight, and reads what came out — both
# the outlook the service holds and the toast it actually sent.
#
# A second run lets the first city's toast land before the move, to a city
# with the same weather, written to the file and left to the watch as the
# stock weather widget does it. The toast already sent was about the old city,
# and the new one has not been reported on: unchecked, the latch carries across
# the first move of a session, and the new city's toast never comes.
#
# Offline by construction: curl, omarchy-weather-location and
# omarchy-notification-send are all replaced on PATH. Skips without `qs`;
# RADAR_REQUIRE_QS makes that skip fatal, which is what CI sets.

source "$(dirname "$0")/harness.sh"
require qs

# ------------------------------------------------------------ the fake world

fake omarchy-weather-location <<'FAKE'
#!/usr/bin/env bash
file=$HOME/.local/state/omarchy/settings/weather.json
mkdir -p "$(dirname "$file")"
printf '{"name":"%s","latitude":%s,"longitude":%s}\n' "$2" "${3%,*}" "${3#*,}" > "$file"
FAKE

# Every toast the service sends, one line each, so the body can be read back.
fake omarchy-notification-send <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HOME/notifications.log"
FAKE

# Slow on purpose, and different per city. Reykjavik and Marmeleiro answer
# with drizzle, Detroit with a downpour, so which response was applied is
# legible in the outlook rather than having to be inferred.
fake curl <<'FAKE'
#!/usr/bin/env bash
url=""
for arg in "$@"; do case "$arg" in https://*) url=$arg ;; esac; done
case "$url" in
  *api.open-meteo.com/v1/forecast*)
    sleep 2
    rate=0.1
    case "$url" in *latitude=42*) rate=2.0 ;; esac
    cat <<JSON
[{"latitude":0,"longitude":0,"timezone":"UTC",
  "minutely_15":{"time":["2026-08-30T10:00","2026-08-30T10:15","2026-08-30T10:30","2026-08-30T10:45"],
                 "precipitation":[$rate,$rate,$rate,$rate],"precipitation_probability":[80,80,80,80]},
  "hourly":{"time":["2026-08-30T10:00"],"cape":[0.0],"wind_gusts_10m":[5.0]}}]
JSON
    ;;
  # Anything else fails, the network lookup with it, so that the only places
  # in play are the ones this test stores.
  *) exit 22 ;;
esac
FAKE


stage_service

cat > "$work/plugin/probe.qml" <<'PROBE'
import QtQuick
import Quickshell
import Quickshell.Io

ShellRoot {
  id: harness

  property int step: 0

  function report(key, value) { console.log("PROBE " + key + "=" + value) }

  Loader {
    id: serviceLoader
    source: Qt.resolvedUrl("Service.qml")
    onStatusChanged: {
      if (status === Loader.Error) harness.report("loaded", "error")
      if (status === Loader.Ready && item) {
        item.settings = {
          alertsEnabled: true, alertRadiusKm: 100, alertMinIntensity: "Light",
          colorScheme: "TITAN", defaultZoom: 7, smoothTiles: true,
          showSnow: true, showLabel: false
        }
      }
    }
  }

  Process { id: setReykjavik; command: ["omarchy-weather-location", "--set", "Reykjavik", "64.1466,-21.9426"] }
  Process { id: setDetroit;   command: ["omarchy-weather-location", "--set", "Detroit", "42.3314,-83.0458"] }

  // 600 ms, so the location change lands inside curl's two-second answer.
  Timer {
    interval: 600
    repeat: true
    running: true
    onTriggered: {
      harness.step++
      var s = serviceLoader.item
      var n = harness.step
      if (!s) { harness.report("loaded", "no"); Qt.quit(); return }

      if (n === 1) {
        harness.report("loaded", "yes")
        setReykjavik.running = true
      } else if (n === 2) {
        s.reloadLocation()
      } else if (n === 3) {
        // The request for Reykjavik is out and will not answer for another
        // second and a half.
        harness.report("inflight", s.checking ? "yes" : "no")
        setDetroit.running = true
      } else if (n === 4) {
        s.reloadLocation()
        harness.report("moved.name", s.locationName)
      } else if (n === 14) {
        harness.report("final.name", s.locationName)
        harness.report("final.outlook", s.outlookLabel)
        harness.report("final.settled", s.checking ? "still-checking" : "settled")
        Qt.quit()
      }
    }
  }
}
PROBE

run_qs 90 HOME="$home"

if [[ $(value loaded) != "yes" ]]; then
  echo "  FAIL  Service.qml did not load under Quickshell" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi

log=$home/notifications.log
[[ -f $log ]] || : > "$log"

check "a check is still in flight when the city changes" "yes" "$(value inflight)"
check "the new city is the one the service holds"        "Detroit" "$(value moved.name)"

# Reykjavik's response arrives after the move. Applying it would report drizzle
# — and say it about Detroit.
check "the outlook is the new city's, not the one in flight" "Heavy" "$(value final.outlook)"
check "and the service is not left checking"                 "settled" "$(value final.settled)"

# The toast is where the mismatch would be visible to a person.
count=$(grep -c . "$log")
check "one toast, not one per response" "1" "$count"

if grep -q "Light rain" "$log"; then
  printf '  FAIL  a toast reported the city in flight\n'
  cat "$log"
  failures=$((failures + 1))
else
  printf '  ok    no toast reports the severity of the discarded response\n'
fi

if grep -q "Detroit" "$log" && grep -q "Heavy rain" "$log"; then
  printf '  ok    the toast names the city whose forecast it carries\n'
else
  printf '  FAIL  the toast does not pair Detroit with its own forecast\n'
  cat "$log"
  failures=$((failures + 1))
fi

# ------------------------------------------- the first move after an alert

cat > "$work/plugin/probe.qml" <<'PROBE'
import QtQuick
import Quickshell
import Quickshell.Io

ShellRoot {
  id: harness

  property int step: 0
  property int movedAt: 0

  function report(key, value) { console.log("PROBE " + key + "=" + value) }

  Loader {
    id: serviceLoader
    source: Qt.resolvedUrl("Service.qml")
    onStatusChanged: {
      if (status === Loader.Error) harness.report("loaded", "error")
      if (status === Loader.Ready && item) {
        item.settings = {
          alertsEnabled: true, alertRadiusKm: 100, alertMinIntensity: "Light",
          colorScheme: "TITAN", defaultZoom: 7, smoothTiles: true,
          showSnow: true, showLabel: false
        }
      }
    }
  }

  Process { id: setReykjavik;  command: ["omarchy-weather-location", "--set", "Reykjavik", "64.1466,-21.9426"] }
  Process { id: setMarmeleiro; command: ["omarchy-weather-location", "--set", "Marmeleiro", "-26.1478,-53.0272"] }

  Timer {
    interval: 600
    repeat: true
    running: true
    onTriggered: {
      harness.step++
      var s = serviceLoader.item
      var n = harness.step
      if (!s) { harness.report("loaded", "no"); Qt.quit(); return }

      if (n === 1) {
        harness.report("loaded", "yes")
        setReykjavik.running = true
      } else if (n === 2) {
        s.reloadLocation()
      } else if (harness.movedAt === 0) {
        // Reykjavik's alert, about two seconds after the reload.
        if (s.notifiedLevel === 0 && n < 15) return
        harness.report("first.notified", s.notifiedLevel > 0 ? "yes" : "no")
        setMarmeleiro.running = true
        harness.movedAt = n
      } else if (n === harness.movedAt + 1) {
        // Nothing but the watch: one change, and no later read to make up for
        // a move that was not recognised as one.
        harness.report("moved.name", s.locationName)
      } else if (n === harness.movedAt + 8) {
        Qt.quit()
      }
    }
  }
}
PROBE

home=$work/home-move
mkdir -p "$home"
run_qs 60 HOME="$home"

if [[ $(value loaded) != "yes" ]]; then
  echo "  FAIL  Service.qml did not load under Quickshell" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi

log=$home/notifications.log
[[ -f $log ]] || : > "$log"

echo
check "the first city's alert lands before the move" "yes"        "$(value first.notified)"
check "the second city is the one the service holds" "Marmeleiro" "$(value moved.name)"
check "the first city was told once"                 "1"          "$(grep -c Reykjavik "$log")"
check "and the second city is told too"              "1"          "$(grep -c Marmeleiro "$log")"

finish "stale forecast"
