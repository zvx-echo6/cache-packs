#!/bin/sh
# Publish an exploded Valhalla build (tilecut --explode) to R2: tiles first, then the index, then current.json last, so a
# phone only sees a build once every tile of it is there. Usage: publish-routing-tiles.sh <build> <work dir> <pbf.md5>
# Needs <work dir>/r2.env (RCLONE_CONFIG_R2_* for Cloudflare R2 and BUCKET=...), readable only by its owner.
set -e
B=$1; W=$2; MD5FILE=$3
D=$W/$B
cd "$D"
find . -name "*.gph" -print0 | xargs -0 -n 64 -P 8 gzip -k -6 -n -f
awk -F'\t' '{ cmd = "stat -c%s " $1 ".gph.gz"; cmd | getline g; close(cmd); print $1 "\t" $2 "\t" $3 "\t" g }' index.tsv > index.tsv.new
mv index.tsv.new index.tsv
gzip -n -9 -c index.tsv > index.tsv.gz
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
# OPEN DECISION before publishing: rclone must reach R2 over the network, so this container cannot use --network=none (the
# rule for every other container in these recipes). On Sherman rootless Podman has no passt, so a container with network
# needs passt installed (needs Matt's go) or a native rclone on the host instead. Run through /opt/echo6/bin/echo6-run.
R="podman run --rm --cgroups=split --env-file $W/r2.env -v $W:/data docker.io/rclone/rclone:1.68.2"
. "$W/r2.env"
$R copy "/data/$B" "r2:$BUCKET/routing/$B" --include "*.gph.gz" --transfers 32 --checkers 32 --header-upload "Cache-Control: public, max-age=31536000, immutable"
$R copy "/data/$B" "r2:$BUCKET/routing/$B" --include "index.tsv.gz" --header-upload "Cache-Control: public, max-age=31536000, immutable"
$R copyto /data/current.json "r2:$BUCKET/routing/current.json" --header-upload "Cache-Control: public, max-age=300"
echo UPLOADED
