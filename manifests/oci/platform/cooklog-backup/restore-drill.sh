#!/bin/sh
# 最新の cooklog の dump（pg_dump -Fc）を使い捨ての PostgreSQL に戻し、dump に含まれる全表の行数と一致するか確かめる。
# 本番の DB には接続しない。一時サーバーは unix socket だけで待ち受け、終了時に消える。
set -eu

work="${WORK_DIR:-/work}"
dump="$work/cooklog.dump"
max_age_hours="${MAX_DUMP_AGE_HOURS:-48}"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[ -f "$dump" ] || fail "no dump at $dump"
age_hours=$(( ($(date +%s) - $(stat -c %Y "$dump")) / 3600 ))
echo "dump: $(stat -c %s "$dump") bytes, ${age_hours}h old"
[ "$age_hours" -le "$max_age_hours" ] || fail "latest dump is older than ${max_age_hours}h"

pg_restore -l "$dump" > "$work/toc" || fail "dump is not a valid archive"
tables=$(grep -c ' TABLE DATA ' "$work/toc" || true)
[ "$tables" -gt 0 ] || fail "dump contains no table data"

export PGDATA="$work/data" PGHOST="$work/run" PGUSER=postgres
rm -rf "$PGDATA" "$PGHOST"
mkdir -p "$PGHOST"

stop() { pg_ctl -m immediate stop >/dev/null 2>&1 || true; }
trap stop EXIT

initdb --username=postgres --auth=trust --encoding=UTF8 --locale=en_US.utf8 >/dev/null
pg_ctl -w -l "$work/server.log" \
  -o "-c listen_addresses='' -c unix_socket_directories=$PGHOST -c fsync=off -c full_page_writes=off" start >/dev/null

# dump の COPY の行数を期待値にして、戻したあとの count(*) と比べる。
pg_restore --no-owner --no-privileges -f - "$dump" | awk '
  /^COPY .* FROM stdin;$/ { table = $2; n = 0; copying = 1; next }
  copying && $0 == "\\." { print table "\t" n; copying = 0; next }
  copying { n++; next }
' > "$work/expected.tsv"
[ -s "$work/expected.tsv" ] || fail "could not count rows in dump"

start=$(date +%s)
createdb cooklog
pg_restore --exit-on-error --no-owner --no-privileges -d cooklog "$dump" >/dev/null
echo "restore: $(( $(date +%s) - start ))s"

rows=0
mismatch=0
while IFS="$(printf '\t')" read -r table expected; do
  actual="$(psql -X -At -d cooklog -c "SELECT count(*) FROM $table")"
  if [ "$actual" != "$expected" ]; then
    echo "MISMATCH $table: dump=$expected restored=$actual" >&2
    mismatch=$((mismatch + 1))
  fi
  rows=$((rows + expected))
done < "$work/expected.tsv"

[ "$mismatch" -eq 0 ] || fail "$mismatch table(s) differ"
echo "OK: $tables tables, $rows rows restored and matched"
