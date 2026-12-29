#!/bin/sh
# Publish an exploded Valhalla build (tilecut --explode) to R2: tiles first, then the index, then a verify gate, then
# current.json last, so a phone only sees a build once every tile of it is there.
# Usage: publish-routing-tiles.sh <build> <work dir> <pbf.md5> [r2.env path, default <work dir>/r2.env]
# Needs the r2.env file (plain NAME=value lines: RCLONE_CONFIG_R2_ACCESS_KEY_ID, RCLONE_CONFIG_R2_SECRET_ACCESS_KEY,
# RCLONE_CONFIG_R2_ENDPOINT and BUCKET), mode 600. The script loads it and shreds it at once; the caller's --on-exit
# shred is the second line of defence.
# The publish uses the host's native rclone (Matt, 2026-12-28).
# Any failure stops the script (set -e) before current.json is touched, so the live manifest stays on the old build.
# Nothing on R2 is ever deleted; the previous build's files stay for rollback.
set -e
B=$1; W=$2; MD5FILE=$3; ENVF=${4:-$W/r2.env}
D=$W/$B
RC="/usr/bin/rclone --config /dev/null"
set -a
. "$ENVF"
set +a
shred -u "$ENVF"
export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare RCLONE_CONFIG_R2_REGION=auto RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
cd "$D"
echo "GZIP START $(date)"
find . -name "*.gph" -print0 | xargs -0 -n 64 -P 8 gzip -k -6 -n -f
awk -F'\t' '{ cmd = "stat -c%s " $1 ".gph.gz"; cmd | getline g; close(cmd); print $1 "\t" $2 "\t" $3 "\t" g }' index.tsv > index.tsv.new
mv index.tsv.new index.tsv
gzip -n -9 -c index.tsv > index.tsv.gz
echo "GZIP DONE $(date)"
SHA=$(sha256sum index.tsv.gz | cut -c1-64)
TILES=$(wc -l < index.tsv)
# %.0f, not %d: the totals pass 2^31
BYTES=$(awk -F'\t' '{s+=$2} END {printf "%.0f", s}' index.tsv)
GZB=$(awk -F'\t' '{s+=$4} END {printf "%.0f", s}' index.tsv)
MD5=$(cut -d' ' -f1 "$MD5FILE")
SPEEDS_SHA=$(sha256sum "$W/default_speeds.json" | cut -c1-64)
cat > "$W/current.json" <<J
{"format": 1, "build": "$B", "valhalla": "3.7.0", "source": "Geofabrik north-america-latest.osm.pbf (md5 $MD5), OpenStreetMap contributors, ODbL 1.0", "built_with": "valhalla_build_tiles 3.7.0, build_admins and build_time_zones on, speed table recipes/routing-default-speeds.json (sha256 $SPEEDS_SHA)", "tiles": $TILES, "bytes": $BYTES, "gz_bytes": $GZB, "index": "$B/index.tsv.gz", "index_sha256": "$SHA", "track_grade": 1}
J
echo "UPLOAD TILES START $(date) tiles=$TILES gz_bytes=$GZB"
$RC copy "$D" "r2:$BUCKET/routing/$B" --include "*.gph.gz" --transfers 32 --checkers 32 --header-upload "Cache-Control: public, max-age=31536000, immutable" --stats 5m --stats-one-line -v
echo "UPLOAD TILES DONE $(date)"
$RC copy "$D" "r2:$BUCKET/routing/$B" --include "index.tsv.gz" --header-upload "Cache-Control: public, max-age=31536000, immutable"
# VERIFY gate: the remote tile count and bytes must match the index, and the remote index must match the local one
RSIZE=$($RC size --json "r2:$BUCKET/routing/$B" --include "*.gph.gz")
RCOUNT=$(echo "$RSIZE" | jq -r .count)
RBYTES=$(echo "$RSIZE" | jq -r .bytes)
echo "remote tiles count=$RCOUNT bytes=$RBYTES; expected count=$TILES bytes=$GZB"
[ "$RCOUNT" = "$TILES" ] || { echo "VERIFY FAILED: tile count"; exit 1; }
[ "$RBYTES" = "$GZB" ] || { echo "VERIFY FAILED: tile bytes"; exit 1; }
ISIZE=$($RC size --json "r2:$BUCKET/routing/$B" --include "index.tsv.gz")
[ "$(echo "$ISIZE" | jq -r .count)" = "1" ] || { echo "VERIFY FAILED: index.tsv.gz missing"; exit 1; }
[ "$(echo "$ISIZE" | jq -r .bytes)" = "$(stat -c%s index.tsv.gz)" ] || { echo "VERIFY FAILED: index.tsv.gz size"; exit 1; }
echo "VERIFY OK $(date)"
# Flip: save the live manifest, upload the new one LAST, read it back
$RC copyto "r2:$BUCKET/routing/current.json" "$W/current.before.json"
$RC copyto "$W/current.json" "r2:$BUCKET/routing/current.json" --header-upload "Cache-Control: public, max-age=300"
$RC copyto "r2:$BUCKET/routing/current.json" "$W/current.readback.json"
cmp "$W/current.json" "$W/current.readback.json"
echo "FLIP DONE $(date)"
echo UPLOADED
