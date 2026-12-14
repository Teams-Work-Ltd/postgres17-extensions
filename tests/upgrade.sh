#!/usr/bin/env bash
# Creates a volume with another PostgreSQL 17 image (by default the official Debian image), then swaps
# only the image and checks it upgrades itself and the bundled extensions can be added.
# usage: tests/upgrade.sh <image> [previous image]
set -uo pipefail
IMG=$1
OLD=${2:-postgres:17-trixie}
TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
C=pgpc-test-upgrade
U=app_admin
ARGS=(postgres -c shared_buffers=256MB -c max_connections=200 -c jit=off)
fail=0

chk() { if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; fail=1; fi; }
q() { docker exec -i $C psql -U $U -d "$1" -v ON_ERROR_STOP=1 -Atq "${@:2}"; }
exts() { q "$1" -c "SELECT string_agg(extname || ' ' || extversion, ', ' ORDER BY extname) FROM pg_extension"; }
stop() { docker stop $C >/dev/null; docker rm $C >/dev/null; }

run() {
	docker run -d --name $C -v $C:/var/lib/postgresql/data --shm-size 256m \
		-e POSTGRES_USER=$U -e POSTGRES_PASSWORD=test -e POSTGRES_DB=postgres "$1" "${ARGS[@]}" >/dev/null
	for _ in $(seq 1 120); do
		[ "$(docker inspect -f '{{.State.Running}}' $C)" = true ] || break
		l=$(docker logs $C 2>&1)
		grep -q "database system is ready to accept connections" <<<"$l" \
			&& grep -qE "init process complete|Skipping initialization" <<<"$l" \
			&& docker exec $C pg_isready -U $U -d postgres -q 2>/dev/null && return 0
		sleep 0.5
	done
	echo "FAIL $1 did not start"
	docker inspect -f 'status={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} error={{.State.Error}}' $C
	docker logs --tail 100 $C 2>&1
	docker rm -f $C >/dev/null 2>&1; docker volume rm $C >/dev/null 2>&1
	exit 1
}

docker rm -f $C >/dev/null 2>&1; docker volume rm $C >/dev/null 2>&1

echo "### seed volume with $OLD"
run "$OLD"
q postgres <<'SQL' || exit 1
CREATE EXTENSION pg_stat_statements;
CREATE TABLE events (id bigint, created_at timestamptz NOT NULL, note text);
INSERT INTO events SELECT g, now() - (g || ' hours')::interval, 'n' || g FROM generate_series(1, 48) g;
-- every BMP character, alone and embedded, to catch collation ordering changes between libc builds
CREATE TABLE corpus (s text);
INSERT INTO corpus SELECT chr(i) FROM generate_series(1, 65535) i WHERE i NOT BETWEEN 55296 AND 57343;
INSERT INTO corpus SELECT 'a' || chr(i) || 'b' FROM generate_series(32, 65535) i WHERE i NOT BETWEEN 55296 AND 57343;
CREATE INDEX corpus_s ON corpus (s);
CREATE DATABASE tenant_a;
-- Keep an extra library in the persisted settings to check that startup preserves it.
ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements', 'auto_explain';
SQL
q tenant_a <<'SQL' || exit 1
CREATE TABLE docs (id int, title text);
INSERT INTO docs SELECT g, md5(g::text) || ' Title ' || chr(65 + g % 58) FROM generate_series(1, 5000) g;
CREATE INDEX docs_title ON docs (title);
SELECT format('CREATE COLLATION test_libc (provider = libc, locale = %L)', datcollate)
FROM pg_database WHERE datname = current_database() \gexec
-- Build in C order, then relabel to the libc locale so the upgrade must reindex it.
CREATE TABLE bad (s text);
INSERT INTO bad SELECT x FROM unnest(ARRAY['a', 'B', 'c', 'D', 'e', 'F', 'g', 'H']) x;
CREATE INDEX bad_s ON bad (s COLLATE "C");
UPDATE pg_index SET indcollation = 'test_libc'::regcollation::oid::text::oidvector
WHERE indexrelid = 'bad_s'::regclass;
-- Exercise the collation repair path even if old and new images happen to use the same libc.
UPDATE pg_collation SET collversion = 'test-old-version' WHERE oid = 'test_libc'::regcollation;
SQL
for db in postgres tenant_a template1; do echo "  $db: $(exts $db)"; done
stop

echo "### swap to $IMG"
run "$IMG"
docker logs $C 2>&1 | grep -E "Image changed|upgrading database|updated extension|reindexing|auto-upgrade" | sort -u | sed 's/^/  /'
chk "healthcheck" 'docker exec $C pg_isready -U $U -d postgres -q'
chk "preload libraries preserved and pg_hint_plan added" '[ "$(q postgres -c "SHOW shared_preload_libraries")" = "pg_stat_statements, auto_explain,pg_hint_plan" ]'
chk "preload change was not persisted" '! docker exec $C cat /var/lib/postgresql/data/postgresql.auto.conf | grep pg_hint_plan'
for db in postgres tenant_a template1; do
	echo "  $db: $(exts $db)"
	chk "$db: no warnings on connect" '[ -z "$(docker exec $C psql -U $U -d $db -Atc "SELECT 1" 2>&1 >/dev/null)" ]'
	chk "$db: no outdated extensions" '[ "$(q $db -c "SELECT count(*) FROM pg_extension e JOIN pg_available_extensions a ON a.name = e.extname WHERE e.extversion <> a.default_version")" = 0 ]'
	chk "$db: comment hints work" 'q $db < "$TEST_DIR/hints.sql" >/dev/null'
done
chk "temporary amcheck extension removed" '[ "$(q tenant_a -c "SELECT count(*) FROM pg_extension WHERE extname = '"'"'amcheck'"'"'")" = 0 ]'
chk "misordered index was reindexed" 'docker logs $C 2>&1 | grep "index bad_s failed amcheck" >/dev/null'
chk "all text indexes valid (heapallindexed)" 'q postgres -c "CREATE EXTENSION amcheck; SELECT bt_index_check('"'"'corpus_s'"'"', true); DROP EXTENSION amcheck" >/dev/null && q tenant_a -c "CREATE EXTENSION amcheck; SELECT bt_index_check('"'"'docs_title'"'"', true), bt_index_check('"'"'bad_s'"'"', true); DROP EXTENSION amcheck" >/dev/null'
chk "data intact" '[ "$(q postgres -c "SELECT count(*) FROM events")" = 48 ] && [ "$(q tenant_a -c "SELECT count(*) FROM docs")" = 5000 ]'
chk "postgis, pgvector and pg_partman can be added to an existing database" 'q tenant_a >/dev/null <<SQL
CREATE EXTENSION postgis;
CREATE EXTENSION vector;
CREATE SCHEMA partman;
CREATE EXTENSION pg_partman WITH SCHEMA partman;
CREATE TABLE places (id bigint, created_at timestamptz NOT NULL, geom geometry(Point, 4326), emb vector(3)) PARTITION BY RANGE (created_at);
SELECT partman.create_parent(p_parent_table := '"'"'public.places'"'"', p_control := '"'"'created_at'"'"', p_interval := '"'"'1 day'"'"');
INSERT INTO places VALUES (1, now(), ST_SetSRID(ST_MakePoint(-0.1278, 51.5074), 4326), '"'"'[1,2,3]'"'"');
DO \$\$ BEGIN IF (SELECT emb <-> '"'"'[1,2,4]'"'"' FROM places) <> 1 THEN RAISE EXCEPTION '"'"'vector distance'"'"'; END IF; END \$\$;
CALL partman.run_maintenance_proc();
SQL'
chk "postgis transforms and measures" 'q tenant_a < "$TEST_DIR/postgis.sql" >/dev/null'
chk "no errors in log" '! docker logs $C 2>&1 | grep -E "ERROR|FATAL"'
stop

echo "### restart"
run "$IMG"
chk "second start skips the upgrade" '! docker logs $C 2>&1 | grep "Image changed" >/dev/null'
chk "hints work after restart" 'q tenant_a < "$TEST_DIR/hints.sql" >/dev/null'
stop

echo "### roll back to $OLD"
run "$OLD"
chk "previous image reads data" '[ "$(q postgres -c "SELECT count(*) FROM events" 2>/dev/null)" = 48 ]'
chk "rollback uses original preload libraries" '[ "$(q postgres -c "SHOW shared_preload_libraries")" = "pg_stat_statements, auto_explain" ]'
stop

echo "### forward again"
run "$IMG"
chk "no warnings on connect" '[ -z "$(docker exec $C psql -U $U -d postgres -Atc "SELECT 1" 2>&1 >/dev/null)" ]'
chk "hints work after forward upgrade" 'q tenant_a < "$TEST_DIR/hints.sql" >/dev/null'
stop
docker volume rm $C >/dev/null

echo "### RESULT: $([ $fail = 0 ] && echo ALL PASS || echo FAILURES)"
exit $fail
