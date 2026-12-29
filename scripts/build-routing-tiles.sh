#!/bin/sh
# Build the North America Valhalla routing tiles and explode them for publishing.
# Usage: build-routing-tiles.sh <build> <src dir> <work dir> <tilecut src>
#   <src dir>     north-america-latest.osm.pbf, valhalla.json, wheels/ (osmium and its dependency wheels, offline pip),
#                 timezones-with-oceans-1970.shapefile.zip (the timezone-boundary-builder release valhalla_build_timezones
#                 downloads), or a ready timezones.sqlite instead of the zip
#   <work dir>    empty folder on a disk with about 140 GB free; ends up holding <build>/ (tiles and index.tsv)
#   <tilecut src> the cache repository's packages/valhalla/tools/tilecut
# Every container runs in rootless Podman (never Docker), started through /opt/echo6/bin/echo6-run, with the build user's
# default Podman storage (the shared store) and --network=none (no passt on Sherman). So nothing inside a container
# downloads: osmium comes from local wheels (pip --no-index), the timezone zip is local (scripts/offline-shims/curl stands in
# for curl inside valhalla_build_timezones), and tilecut is built and run on the host. tilecut needs cargo on PATH; set
# CARGO_HOME and CARGO_TARGET_DIR (inside the job folder) before calling. Host downloads (the OSM relation, the speed table
# and the crates) use the host's network.
# Then scripts/publish-routing-tiles.sh <build> <work dir> <pbf.md5> uploads it.
set -e
B=$1; S=$2; W=$3; T=$4
I=ghcr.io/valhalla/valhalla-scripted:3.7.0
PY=docker.io/library/python:3.12-slim
HERE=$(cd "$(dirname "$0")" && pwd)
P="podman run --rm --network=none --cgroups=split"   # split: the container stays in the echo6-run job unit's cgroup
# OpenStreetMapSpeeds/schema default_speeds.json, pinned to the commit of 2022-02-14
SPEEDS_URL=https://raw.githubusercontent.com/OpenStreetMapSpeeds/schema/c9c6872d5ec656f5d290944b44eb1a103ed539fa/default_speeds.json
SPEEDS_SHA=9953f78c2407b8d2e3701fce6cc93c6a91b207a365a5d2f5564a6d1c231e5ba7
# Country boundaries the extract cuts (members outside North America); fetched whole from the OSM API. 148838 = US.
BOUNDARIES="148838"
mkdir -p "$W/admin"
cp "$HERE/merge_speeds.py" "$HERE/osm_to_pbf.py" "$HERE/../recipes/routing-speed-corrections.json" "$W/admin/"
cp "$HERE/../recipes/routing-graph.lua" "$W/admin/graph.lua"   # track grade: Valhalla 3.7.0 graph.lua plus one block

# timezone database: a ready one in <src dir>, else built offline with the image's valhalla_build_timezones
if [ -s "$S/timezones.sqlite" ]; then
  TZ_DB=/src/timezones.sqlite
else
  mkdir -p "$W/tz"
  $P -e PATH=/shim:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin -v "$HERE/offline-shims":/shim:ro -v "$S":/src:ro -v "$W/tz":/tz -w /tz \
    --entrypoint sh $I -c 'valhalla_build_timezones > /tz/timezones.sqlite'
  [ -s "$W/tz/timezones.sqlite" ] || { echo "timezones.sqlite not built" >&2; exit 1; }
  sha256sum "$W/tz/timezones.sqlite"
  TZ_DB=/work/tz/timezones.sqlite
fi

# config: the previous build's, paths moved to /work, our admin db and speed table
$P --entrypoint jq -v "$S":/src:ro $I --arg tz "$TZ_DB" \
  '.mjolnir.tile_dir="/work/valhalla_tiles" | .mjolnir.tile_extract="/work/valhalla_tiles.tar" | .mjolnir.traffic_extract="/work/traffic.tar"
   | .mjolnir.admin="/work/admin/admins.sqlite" | .mjolnir.timezone=$tz | .mjolnir.transit_dir="/work/transit_tiles"
   | .mjolnir.concurrency=12 | .mjolnir.default_speeds_config="/work/default_speeds.json" | .mjolnir.graph_lua_name="/work/admin/graph.lua"' /src/valhalla.json > "$W/valhalla.json"

# admin db: the extract plus the full boundary relations, so the US polygon is complete (osmium installed offline from wheels)
$P -v "$W/admin":/a -v "$S/wheels":/wheels:ro $PY pip install -q --root-user-action ignore --no-index --find-links /wheels --target /a/pylib osmium
EXTRA=""
for R in $BOUNDARIES; do
  curl -sSf -A "cache-packs routing build" -o "$W/admin/r$R.osm" "https://api.openstreetmap.org/api/0.6/relation/$R/full"
  $P -e PYTHONPATH=/a/pylib -v "$W/admin":/a --entrypoint python3 $I /a/osm_to_pbf.py /a/r$R.osm /a/r$R.osm.pbf
  EXTRA="$EXTRA /work/admin/r$R.osm.pbf"
done
$P --memory 8g -v "$S":/src:ro -v "$W":/work --entrypoint valhalla_build_admins $I \
  -c /work/valhalla.json /src/north-america-latest.osm.pbf $EXTRA > "$W/admin/build.log" 2>&1
if grep -q "United States (148838) is degenerate" "$W/admin/build.log"; then echo "US boundary still incomplete" >&2; exit 1; fi

# speed table: the published one with our corrections
curl -sSf -o "$W/admin/default_speeds.published.json" "$SPEEDS_URL"
echo "$SPEEDS_SHA  $W/admin/default_speeds.published.json" | sha256sum -c -
$P -v "$W/admin":/a $PY python -I /a/merge_speeds.py \
  /a/default_speeds.published.json /a/routing-speed-corrections.json /a/default_speeds.json
cp "$W/admin/default_speeds.json" "$W/default_speeds.json"
sha256sum "$W/default_speeds.json"

R="$P --memory 13g --memory-swap 13g --cpus 14 -v $S:/src:ro -v $W:/work"
# parse and build the graph (12 threads), then enhance (6 threads: 12 ran out of memory at 12 GB) through cleanup
$R --entrypoint valhalla_build_tiles $I -c /work/valhalla.json -s initialize -e build -j 12 /src/north-america-latest.osm.pbf
$R --entrypoint valhalla_build_tiles $I -c /work/valhalla.json -s enhance -e cleanup -j 6 /src/north-america-latest.osm.pbf
$R --entrypoint valhalla_build_extract $I -c /work/valhalla.json -v

# one file per tile plus index.tsv: tilecut built on the host (crates fetched, then built offline) and run natively
( cd "$T" && cargo fetch --locked && cargo build --release --offline --locked )
"${CARGO_TARGET_DIR:-$T/target}/release/tilecut" --explode "$W/valhalla_tiles.tar" "$W/$B"
rm -rf "$W/valhalla_tiles" "$W/admin/pylib" "$W/admin"/r*.osm
